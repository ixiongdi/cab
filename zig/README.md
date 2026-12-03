# cabz — 纯 Zig CAB 网关（重写分支 MVP）

`zig-rewrite` 分支的第一个可运行里程碑：**纯 Zig 0.17.1、零第三方依赖**的 CAB 网关。
只用标准库：`std.http.Server` / `std.http.Client` / `std.json` / `std.crypto` / `std.Io` / `std.Thread`。
`build.zig.zon` 的 `dependencies` 为空，不链接 libc，不引入 C 文件。

## 当前状态

已在真实链路上验证：

- `zig build` / `zig build test` 通过；
- 通过本机 Anthropic 兼容上游（3425）转发非流式与 SSE 流式请求；
- **真实 Claude Code 无头模式**经 cabz（3125）输出 `CAB ok`；
- 请求日志写入 `~/.cabz/logs/requests.jsonl`。

验证记录（节选）：

```text
POST /v1/messages?beta=true  model=opencode-go/deepseek-v4.1-flash[1m]  status=200  stream=true  bytes_in=65733
```

## 已实现

| 能力 | 状态 |
| --- | --- |
| HTTP/1.1 服务端（keep-alive、chunked、流式） | ✅ |
| 每连接一个线程（Windows 无 Evented） | ✅ |
| 路由、CORS、OPTIONS | ✅ |
| 鉴权：`Authorization: Bearer` / `x-api-key` | ✅ |
| `GET /health`、`GET /v1/models`（Anthropic/OpenAI 兼容形状） | ✅ |
| `POST /v1/messages`（含 `count_tokens`） | ✅ 同协议直通 |
| `POST /v1/chat/completions`、`/v1/responses` | ✅ 同协议直通 |
| SSE 流式转发（上游 → 下游，边读边写） | ✅ |
| 请求体 `model` 重写为路由选中的上游模型 | ✅ |
| 配置：JSON（含 provider / route / key / 日志目录） | ✅ 纯 std.json |
| 上游 HTTPS（系统 CA）、`HTTP(S)_PROXY` 环境变量 | ✅ std.http.Client |
| JSONL 请求日志（互斥写） | ✅ |
| `--init` / `--config` / `--host` / `--port` / `--version` | ✅ |

## 构建与运行

```bash
cd zig
zig build
zig build test

# 生成默认配置 ~/.cabz/config.json（已存在会报错，避免覆盖密钥）
./zig-out/bin/cabz.exe --init

# 编辑配置后启动，默认 127.0.0.1:3125
./zig-out/bin/cabz.exe
```

按仓库约定，3125 上只能有一个网关实例。切换测试时先停掉 Rust 的 `dev:server`，
或给 cabz 传 `--port` 用临时端口（仅开发期）。

## 配置

默认路径 `~/.cabz/config.json`，字段：

```json
{
  "host": "127.0.0.1",
  "port": 3125,
  "gateway_key": "本地网关密钥",
  "log_dir": "",
  "max_body_bytes": 104857600,
  "providers": [
    {
      "id": "anthropic",
      "kind": "anthropic",
      "base_url": "https://api.anthropic.com",
      "api_key": "sk-ant-...",
      "auth": "auto",
      "models": ["claude-sonnet-4-5"],
      "headers": [{"name": "anthropic-beta", "value": "..."}],
      "enabled": true
    }
  ],
  "routes": [
    {"name": "auto", "provider": "anthropic", "model": "claude-sonnet-4-5"}
  ]
}
```

- `kind`：`anthropic` | `openai` | `openai_responses`。
- `auth`：`auto`（Anthropic 用 `x-api-key`，OpenAI 用 Bearer）| `x_api_key` | `bearer`。
- `base_url`：写 `https://host` 或 `https://host/v1` 均可，拼接时会去重 `/v1`。
- `host` 目前必须是 IP 字面量（如 `127.0.0.1`），不支持主机名解析。
- 客户端请求 `model: "auto"`、`"cab/auto"`、`"*/auto"` 时走 `routes` 里的 `auto`；
  显式模型按 route 名 → provider 模型 → `provider-id/model` 前缀 → 单 provider 直通依次匹配。
- 网关认证对 `/v1/*` 生效；`/health` 不鉴权。

## Claude Code 无头验证

先启动 cabz（见上），然后：

```powershell
powershell -File zig/scripts/test-cc.ps1 -Config "$env:USERPROFILE\.cabz\config.json"
```

脚本从配置读取端口和 `gateway_key`，用临时 `--settings` 覆盖 `ANTHROPIC_BASE_URL` /
`ANTHROPIC_AUTH_TOKEN`，硬超时 120 秒，超时会 kill `claude.exe`。期望输出 `CAB ok`。

## 代码结构

```text
zig/
├── build.zig
├── build.zig.zon          # dependencies 为空
├── src/
│   ├── main.zig           # CLI、配置加载、进程装配
│   ├── config.zig         # Config/Provider/Route + 校验
│   ├── server.zig         # accept、连接线程、路由、鉴权、/v1/models
│   ├── gateway.zig        # 模型选择、请求重写、上游代理、SSE 转发
│   ├── logger.zig         # JSONL 请求日志
│   └── util.zig           # 路径/头/状态码/ISO8601/常量时间比较
└── scripts/test-cc.ps1    # 真实 Claude Code 冒烟测试
```

## 设计要点 / 踩过的坑

1. **读取 body 会让 head 缓冲区失效**。`Request.head.target` 必须在读 body 前复制，
   否则后续路由会拿到 body 字节（曾导致路径变成 JSON 片段、全部 501）。
   需要的请求头也通过 `HeaderSnapshot` 在读 body 前复制。
2. **`std.json.Value` + `parse_numbers = false` 重写 `model`**：保留原始数字精度，
   其余字段按插入顺序重新序列化。
3. **每请求 arena**：body、JSON、header、URL 统一在请求结束时释放；SSE 期间持有到流结束。
4. **`accept-encoding: identity`**：避免上游 gzip 后我们转发未解压字节。
5. **Windows 并发模型**：`std.Io.Threaded`，每条 SSE 连接占一个线程；本机网关场景足够。

## 尚未实现（按优先级）

1. **持久化**：当前是 JSON 配置 + JSONL 日志，不兼容 SQLite `cab.db`。零依赖路线要么实现
   纯 Zig 存储（追加日志 + 快照），要么明确接受 vendored `sqlite3.c`（这就不再是“纯 Zig”）。
2. **跨协议转换**：Anthropic ↔ OpenAI Chat ↔ Responses（旧网关约 12.9k 行的核心）。
3. **路由策略**：fallback、429/重试/退避、provider 健康、quota、cache affinity、请求整形。
4. **管理 API 与前端**：`/api/providers`、`/api/routes`、dashboard、静态 UI。
5. **Agent 配置写入**、catalog 同步、AA benchmark。
6. **运行时健壮性**：连接数上限、超时、客户端断开取消、优雅退出、Windows 服务、自更新。
7. **HTTP/2 / 入站 TLS**（本机 HTTP 不需要；std 只有 TLS 客户端，没有 TLS 服务端）。

## 与 Rust 版的关系

旧实现保留在 `main` 分支不动；本目录是独立构建，不改 Cargo/Vite 工程。
需要回滚时直接切回 `main`，Rust 版本仍是功能完整的参考实现（oracle）。
