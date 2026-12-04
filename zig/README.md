# cabz — 纯 Zig Magpie 兼容网关（重写分支 MVP）

`zig-rewrite` 分支的 Magpie Go → Zig 迁移工程：**纯 Zig 0.17.1、零第三方依赖**的私有 Magpie 网关。
迁移状态与方法见 [MIGRATION.md](MIGRATION.md)；Magpie 参考提交 `fd47b45cd`。
只用标准库：`std.http.Server` / `std.http.Client` / `std.json` / `std.crypto` / `std.Io` / `std.Thread`。
`build.zig.zon` 的 `dependencies` 为空，不链接 libc，不引入 C 文件。

## 两种模式

- **默认（Magpie drop-in）**：读取 `~/.config/magpie`（或便携 `data/`）里的
  `providers.json` / `settings.json` / `caller-keys.json`，按
  `MAGPIE_ADDR` > `settings.port` > **3425** 监听，提供 `/` info、`/v1/models`、
  Ollama 只读端点、`/v1/magpie/admin/*` 的只读视图与 routing-group 的
  create/update/delete，以及 `/v1/messages`、`/v1/chat/completions`、`/v1/responses`
  的现有网关核心。未 port 的 Magpie API 明确返回 501；未知路径返回 Go mux
  的纯文本 404。provider/key 管理、catalog、usage 账本与 CLI 列表尚未 port。
- **`--cab`（CAB 原生模式）**：旧的 `~/.cabz/config.json` 网关（3125），
  保留 routes / CAB 管理 API / 内嵌 UI，供本仓库开发与回归；它不是
  Magpie 兼容面。

## 当前状态

CAB 原生模式（`--cab`）已在真实链路上验证：

- `zig build` / `zig build test` 通过；
- 通过本机 Anthropic 兼容上游（3425）转发非流式与 SSE 流式请求；
- **真实 Claude Code 无头模式**经 cabz（3125）输出 `CAB ok`；
- 请求按天写入 `~/.cabz/logs/YYYY-MM-DD.jsonl`，启动时回放重建内存聚合；
- `/api/logs`、`/api/usage/summary`、`/api/dashboard/stats` 返回真实 token 统计；
- **Anthropic ↔ OpenAI Chat ↔ OpenAI Responses 全组合协议翻译**（请求、非流式响应、SSE 流式）已跑通：
  Claude Code → Anthropic 协议 → cabz → Chat / Responses 上游均输出 `CAB ok`。

Magpie 模式（默认）已通过隔离沙盒的差分对拍：核心套件 22/22 与 oracle
（pin `fd47b45cd`）一致，覆盖 `/` info、`/v1/models`、三协议 JSON/SSE、
重试/错误体、admin 的 providers / gateway-keys / routing-groups 视图、
单个 group 读取与 routing-group create/update/delete，以及鉴权与
`Cache-Control: no-store`。已知近似项（无 catalog 的价格/context/images、
spend 为零、无 IANA 时区名、其余 admin action 501）记录在
`parity/matrix.md`。

验证记录（节选）：

```text
# Anthropic 客户端直连 Anthropic 上游
POST /v1/messages?beta=true  agent=claude-code  status=200  stream=true
input_tokens=98  cache_read_tokens=16128  output_tokens=5  total_tokens=16231

# Anthropic 客户端（Claude Code）→ OpenAI Chat 上游，经协议翻译
Claude Code: CAB ok
POST /v1/messages  status=200  stream=true  output_tokens=4
工具轮：Claude Code --output-format json 返回 num_turns=2（tool_use/tool_result 翻译生效）

# OpenAI Chat 客户端 → Anthropic 上游，经协议翻译
POST /v1/chat/completions  status=200
{"choices":[{"message":{"content":"CAB zig ok"},"finish_reason":"stop"}], ...}
流式：chat.completion.chunk + data: [DONE]

# Claude Code → OpenAI Responses 上游，经协议翻译
Claude Code: CAB ok
工具轮：--output-format json 返回 num_turns=2，cache_read=16128

# OpenAI Chat 客户端 → OpenAI Responses 上游
非流式：content="RESP up ok"；流式：chat.completion.chunk + [DONE]

# 路由组 / fallback / retry
group=coding: bad → good, 200, x-cab-provider=good
GET /api/providers /api/groups /api/routes /api/gateway: 200
429 + Retry-After: 1: 客户端只收到最终 200/SSE，latency≈1000ms
```

## 已实现（CAB 原生模式 `--cab`）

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
| Anthropic / Chat / Responses 三种协议任意组合互转 | ✅ 请求 + 非流式 + SSE |
| 供应商多 endpoint / 多 key 轮换 | ✅ |
| per-key 健康冷却、key 级协议过滤 | ✅ |
| 路由组 match / off / weighted / patience / firstToken / sink | ✅ firstToken 同协议、sink 429 排队 |
| `auto/<model>` found group、`/v1/models` 组/auto 条目 | ✅ |
| 会话 affinity（provider/model/key 粘滞，auto/strict/off，TTL 清理） | ✅ 持久化 |
| 供应商 / 路由组 / 路由 CRUD + 原子持久化 + 热加载 | ✅ |
| `/api/usage/records` 用量明细 | ✅ |
| CLI：`providers` / `groups` / `routes` / `gateway` | ✅ 只读 |
| 静态 UI 服务（`--ui-dir`，MIME/SPA fallback/缓存） | ✅ |
| 内嵌 fallback UI（供应商/路由组/路由/网关/用量） | ✅ 零依赖单页 |
| 翻译层的 thinking / tool_call / tool_result / usage | ✅ 常见形状 |
| 配置：JSON（含 provider / route / key / 日志目录） | ✅ 纯 std.json |
| 上游 HTTPS（系统 CA）、`HTTP(S)_PROXY` 环境变量 | ✅ std.http.Client |
| 上游重试 / fallback 链 / provider 冷却 | ✅ |
| 按天 JSONL 请求日志 + 启动回放 + 保留天数 | ✅ |
| `/api/logs`（过滤/分页/清空） | ✅ |
| `/api/usage/summary`（day/week/month/all） | ✅ |
| `/api/dashboard/stats` | ✅ |
| token 用量提取（Anthropic / OpenAI JSON + SSE） | ✅ |
| `--init` / `--config` / `--host` / `--port` / `--version` | ✅ |

## 构建与运行

```bash
cd zig
zig build
zig build test

# Magpie 模式（默认；监听 MAGPIE_ADDR > settings.port > 127.0.0.1:3425）
./zig-out/bin/cabz.exe serve

# 隔离沙盒（测试用；不碰 ~/.config/magpie 与 3425）
./zig-out/bin/cabz.exe --data-dir "$TEMP/magpie-sandbox" serve
# --magpie PATH 是 --data-dir 的别名：给出 providers.json 或其所在目录

# 只读 CLI（默认 Magpie 模式）
./zig-out/bin/cabz.exe gateway-key list --data-dir "$TEMP/magpie-sandbox"

# CAB 原生模式（3125）
./zig-out/bin/cabz.exe --cab --init             # 生成 ~/.cabz/config.json
./zig-out/bin/cabz.exe --cab                    # 编辑配置后启动，默认 127.0.0.1:3125
./zig-out/bin/cabz.exe --cab --ui-dir "C:/Users/ixion/workspace/cab/web/dist"
./zig-out/bin/cabz.exe --cab providers          # 旧只读 CLI
```

`--config` / `--host` / `--port` / `--ui-dir` / `--init` 会选中 CAB 原生模式；
Magpie 模式的地址只能用 `MAGPIE_ADDR`（或 settings.json）指定。
按仓库约定，3125 上只能有一个 CAB 网关实例；Magpie 模式默认的 3425 也不要与
正在运行的 Magpie 同时使用，测试请用 `--data-dir` + `MAGPIE_ADDR` 隔离。

## 配置

默认路径 `~/.cabz/config.json`；也可以用 `--magpie PATH` 直接读取 Magpie 的
`~/.config/magpie/providers.json`（保留 chat/responses/anthropic 多 endpoint 与多 key；
Gemini endpoint 暂不参与选路）。字段：

```json
{
  "host": "127.0.0.1",
  "port": 3125,
  "gateway_key": "本地网关密钥",
  "log_dir": "",
  "log_retention_days": 30,
  "max_attempts": 3,
  "fallback_cooldown_seconds": 60,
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
  "groups": [
    {
      "id": "coding",
      "name": "Coding",
      "strategy": "ordered",
      "members": ["anthropic/claude-sonnet-4-5", "openai/gpt-5.5"]
    }
  ],
  "routes": [
    {
      "name": "auto",
      "group": "coding"
    },
    {
      "name": "claude",
      "group": "coding",
      "match": ["claude-*"]
    }
  ]
}
```

- `kind`：`anthropic` | `openai` | `openai_responses`；兼容旧配置。
- `endpoints`：`anthropic` / `chat` / `responses` / `gemini` 各自 base URL；存在时优先于 `kind` + `base_url`。
- `keys`：Magpie 多 key 列表（不暴露 key 值给管理 API）；按 provider 路由模式轮换，失败 key 会冷却。
- `routing`：`""`/`smart`、`order`、`rotate`、`weight`；`usage`/`drain` 暂按 rotate 近似。
- `auth`：`auto`（按上游协议选 `x-api-key`/Bearer）| `x_api_key` | `bearer`。
- `base_url`：写 `https://host` 或 `https://host/v1` 均可，拼接时会去重 `/v1`。
- `host` 目前必须是 IP 字面量（如 `127.0.0.1`），不支持主机名解析。
- 客户端请求 `model: "auto"`、`"cab/auto"`、`"*/auto"` 时走 `routes` 里的 `auto`；
- `model: "auto/<model>"` 按 Magpie 的 found group 解析：所有启用且模型列表含该 model 的 provider；
  显式模型按 route 名 → provider 模型 → `provider-id/model` 前缀 → 单 provider 直通依次匹配。
- 网关认证对 `/v1/*` 生效；`/health` 与管理 API 不鉴权（仅监听本机）。
- `log_retention_days`：启动/换日时删除更早的每日日志文件；`0` 表示永久保留。
- `groups[]`：路由组，成员写 `provider/model` 或嵌套 `group/<id>`；`strategy` 为 `ordered` / `weighted` / `manual`。
  `weighted` 按权重轮换首个候选；`manual` 使用 `pick`（为空取第一个成员）。
  `off` 关闭指定成员；`match` 是 `provider/model` glob，匹配到的模型追加在命名成员之后。
- `routes[]`：`group` 路由到路由组，或直接写 `provider` + `model`；`match` 是请求模型名的 glob（如 `claude-*`）。
- `routes[].fallback`：路由主候选之后追加的 provider/model；可跨协议。
- `affinity`：`auto` / `session` / `off` / `strict`。按 `x-magpie-session`、
  `x-claude-code-session-id` / `agent-id`、`x-codex-parent-thread-id` 把会话固定到上次成功的 provider/model；
  `strict` 在固定 provider 不可用时返回 503。粘滞结果写入 `~/.cabz/affinity.json`
  （可用 `affinity_file` 覆盖），key 只存 hash；`affinity_ttl_seconds` 默认 7 天，
  过期会话在下次写入时清理。
- `max_attempts`：单请求最多上游尝试次数（1 关闭重试）。
- `fallback_cooldown_seconds`：可重试失败后 provider 冷却基数，失败次数越多冷却越长（上限 5×）。

## 管理 API

下列 CAB 管理 API 只在 `--cab` 模式存在（默认 Magpie 模式的 `/api/*` 是
`hello`/`version`/`tags`/`show`）。Magpie 模式另有
`/v1/magpie/admin/*`：要求 `caller-keys.json` 里带 `admin` scope 的 key
（`local` 或 `any`），返回 `Cache-Control: no-store`，浏览器
Origin/Sec-Fetch 请求一律 403。已 port：`GET providers`、
`GET gateway-keys`、`GET routing-groups`、`GET routing-groups/{id}`、
`POST routing-groups/{create,update,delete}`。其余 admin action（provider/
key 管理、group 的 save/copy/switch/arrange/pick/defaults/template/share/
import/show、sign-in）明确返回 501；API 未列出的 action 返回与 oracle
相同的 404 JSON。

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| GET | `/api/logs?page=&per_page=&agent=&provider=&model=&status=` | 分页请求日志（最新在前） |
| DELETE | `/api/logs` | 清空日志文件与聚合 |
| GET | `/api/usage/summary?range=day\|week\|month\|all` | token/成本汇总，按 provider/model/agent 分组 |
| GET | `/api/usage/records?range=&page=&per_page=` | 用量明细（provider/model/agent/token/cost） |
| GET | `/api/dashboard/stats` | 总请求/总 token/活跃 provider/model/最近 5 条 |
| GET/POST | `/api/providers` | 供应商列表 / 新增 |
| GET/PUT/DELETE | `/api/providers/{id}` | 供应商详情 / 更新 / 删除 |
| GET/POST | `/api/groups` | 路由组列表 / 新增 |
| GET/PUT/DELETE | `/api/groups/{id}` | 路由组详情 / 更新 / 删除 |
| GET/POST | `/api/routes` | 路由列表 / 新增 |
| GET/PUT/DELETE | `/api/routes/{name}` | 路由详情 / 更新 / 删除 |
| GET | `/api/gateway` | 网关 host/port/version 与 provider/group/route 数量 |
| GET | `/health`、`/api/health` | 健康检查 |

## 协议翻译

客户端路径决定**客户端协议**，`provider.kind` 决定**上游协议**：

| 客户端 | 上游 | 行为 |
| --- | --- | --- |
| `/v1/messages` | `kind: anthropic` | 原样直通 |
| `/v1/chat/completions` | `kind: openai` | 原样直通 |
| `/v1/messages` | `kind: openai` | Anthropic → Chat 翻译 |
| `/v1/chat/completions` | `kind: anthropic` | Chat → Anthropic 翻译 |
| `/v1/responses` | `kind: openai_responses` | 原样直通 |
| `/v1/responses` | `kind: anthropic` / `openai` | Responses → Anthropic / Chat 翻译 |
| `/v1/messages` / `/v1/chat/completions` | `kind: openai_responses` | Anthropic / Chat → Responses 翻译 |
| `/v1/messages/count_tokens` 跨协议 | — | 返回 501（只支持同协议） |

翻译遵循 [Magpie](https://github.com/yetone/magpie) 的 IR 思路（`internal/gateway/ir.go`、
`anthropic.go`、`chat.go`、`responses.go`，MIT）：先把请求读成 protocol-neutral 的 `Request`
（text / image / tool_call / tool_result / thinking），再按上游协议构建；响应同样先读成
`Result` / SSE 事件，再编码成客户端协议。Zig 实现是独立编写的精简版，不是代码移植。

已覆盖：system、text、base64/URL 图片、工具定义与调用/结果、thinking、stop reason、
usage（含 cache token）、Responses 的 output_text / reasoning summary / function_call、
SSE 流式事件顺序（含 `sequence_number`、`response.completed` 的完整 output/usage）。

已知简化：

- Responses 的 encrypted reasoning、custom tool / tool_search、file item 不解析
- unsigned thinking 回放、Chat 工具结果里的图片
- Chat 历史 `reasoning_content` 无条件回传，严格的 OpenAI 兼容服务可能需要按 host 关闭
- 错误事件统一成简单 JSON/`api_error`，未完整复刻各协议的 vendor error 事件
- provider / group / route 均已支持写 API、原子持久化与热加载
- 删除被 route 引用的 group 会返回 400；先改 route 或删 route
- `--cab --magpie` 加载的 providers.json 只读，不会被写回；默认 Magpie 模式读取的
  `providers.json` 同样只读（管理写操作在 M6）
- `weighted` 目前按请求轮换首个候选，不等同 Magpie 的完整 smooth weighted round-robin
- affinity 已落盘，但仍是简单 JSON 重写；没有 Magpie 的 30 分钟会话清理/窗口
- key 已按 hash 粘滞；账号（accounts）粘滞待补
- 组级 `patience` 已按重试次数近似；`firstToken` 已在同协议流式路径生效
- `sink` 已生效：429 时匹配 provider/group 的 sink 会排到队尾 60s
- 翻译路径的 firstToken、rules/classifier 待补
- 组级 rules/classifier 待补
- key 路由的 `smart` / `usage` / `drain` 是 rotate/weight 近似；没有 per-key usage 统计

## Claude Code 无头验证

先启动 cabz（见上），然后：

```powershell
# Magpie 模式（隔离沙盒；地址取 MAGPIE_ADDR/settings，key 取 caller-keys.json）
powershell -File zig/scripts/test-cc.ps1 -MagpieHome "$env:TEMP\magpie-sandbox"

# CAB 原生模式
powershell -File zig/scripts/test-cc.ps1 -Config "$env:USERPROFILE\.cabz\config.json"
```

脚本用临时 `--settings` 覆盖 `ANTHROPIC_BASE_URL` / `ANTHROPIC_AUTH_TOKEN`，不改
`~/.claude/settings.json`；硬超时 120 秒，超时只 kill 脚本自己启动的 `claude.exe`
PID（不会动其他会话）。期望输出 `CAB ok`。

## 代码结构

```text
zig/
├── build.zig
├── build.zig.zon          # dependencies 为空
├── src/
│   ├── main.zig           # CLI、配置加载、进程装配
│   ├── config.zig         # Config/Provider/Route + 校验
│   ├── server.zig         # accept、路由、鉴权、/v1/models、管理 API
│   ├── gateway.zig        # 模型选择、请求重写、上游代理、SSE 转发
│   ├── health.zig         # provider 冷却/恢复
│   ├── magpie_config.zig  # Magpie providers.json 兼容读取
│   ├── store.zig          # 按天 JSONL、启动回放、聚合、查询/保留
│   ├── usage.zig          # JSON/SSE token 与成本提取
│   ├── config.zig       # Provider / Route / Group 数据模型
│   ├── ui/index.html    # 内嵌管理 UI（编译进二进制）
│   ├── protocol/
│   │   ├── ir.zig         # protocol-neutral Request/Result/Part
│   │   ├── anthropic.zig  # Messages 读取/构建/响应
│   │   ├── chat.zig       # Chat 读取/构建/响应
│   │   ├── responses.zig  # Responses 读取/构建/响应 + SSE sink
│   │   └── translate.zig  # 三种协议之间的 SSE 状态机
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
6. **文件存储**：每日 JSONL 是唯一事实来源；启动时回放重建聚合，没有快照文件。
   只有 `/v1/messages`、`/v1/chat/completions`、`/v1/responses` 会写请求日志。
7. **用量提取**：非流式解析响应 JSON；流式逐行解析 `data:` 事件中的 `usage`，
   按字段取最大值合并（Anthropic 的 `message_start` + `message_delta`、OpenAI 末尾 usage）。
8. **路由组**（参考 Magpie 的 `provider.Group`）：`provider/model` 与嵌套 `group/<id>` 成员、
   `ordered` / `manual` 选路、glob 路由匹配；请求解析顺序为 group → route → provider/model。
9. **代理重试**（参考 Magpie 的 fallback 原则）：只在还没有向客户端写过响应时重试；
   可重试状态包括 401/402/403/404/408/409/425/429/5xx；优先尝试 fallback，
   429 的 `Retry-After` 会延长等待；失败的 provider 冷却后下次请求排到后面。
   目前没有上游连接/首字节硬超时，客户端断开也只会终止正在写的流。

## 尚未实现（按优先级）

1. **SQLite 兼容/迁移**：当前文件存储不读 `cab.db`；迁移旧数据需要一次性导出脚本。
   日志量很大时可加聚合快照/压缩，避免启动回放变慢。
2. **协议翻译细节**：Responses encrypted reasoning / custom tool / tool_search、
   工具结果图片、unsigned thinking 回放、厂商私有字段和完整的错误事件。
3. **路由策略（剩余）**：多 key/账号轮换、quota、cache affinity、请求整形、
   上游连接/首字节超时。
4. **管理 API（读写）与前端**：provider/route/group 的增删改、热加载、dashboard、静态 UI。
5. **Agent 配置写入**、catalog 同步、AA benchmark。
6. **运行时健壮性**：连接数上限、超时、客户端断开取消、优雅退出、Windows 服务、自更新。
7. **HTTP/2 / 入站 TLS**（本机 HTTP 不需要；std 只有 TLS 客户端，没有 TLS 服务端）。

## 迁移状态

完整映射、已完成模块和下一批 port 见 [MIGRATION.md](MIGRATION.md)。当前已经能直接跑
Magpie 的 `providers.json`，但多 endpoint、多 key、GUI/plugins 等仍是后续 port。

## 与 Rust 版的关系

旧实现保留在 `main` 分支不动；本目录是独立构建，不改 Cargo/Vite 工程。
需要回滚时直接切回 `main`，Rust 版本仍是功能完整的参考实现（oracle）。
