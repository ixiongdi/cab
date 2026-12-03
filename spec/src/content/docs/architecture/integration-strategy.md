---
title: 集成策略
description: CAB 持续集成与自底向上组装策略
chapter: architecture
order: 2
---

## 策略选择

CAB 采用 **自底向上 + 持续集成**：

1. **单元层**：`cab-core`、`cab-db` 纯函数与存储逻辑独立测试
2. **组件层**：`cab-services::route_resolver`、`cab-gateway::protocol` 与 mock RouteCatalog
3. **服务层**：`cab-api` handler 与真实 `InMemoryStore`
4. **系统层**：`cab-srv` 全路由 + 前端 build 产物

## 集成顺序（与依赖方向一致）

```
cab-core
  ↓
cab-db
  ↓
cab-services
  ↓
cab-api ──┐
cab-gateway ──┤ 共享 InMemoryStore
  ↓
cab-srv / src-tauri
  ↓
Vue Vapor 静态资源（web/dist/）
```

## CI 流水线（`.github/workflows/ci.yml`）

| Job             | 步骤                                                                        |
| --------------- | --------------------------------------------------------------------------- |
| rust-checks     | `cargo fmt --check` → `cargo clippy -D warnings` → `cargo test --workspace` |
| frontend-checks | `npm ci` → `npm run check` → `npm run test:unit` → `npm run build`          |

## 本地集成验证

```bash
cargo test --workspace
npm run build
cargo run -p cab-srv   # 合并 gateway + api + 静态前端
```

## 风险与缓解

| 风险                              | 缓解                                           |
| --------------------------------- | ---------------------------------------------- |
| 内存 store 与磁盘 settings 不一致 | `update_settings` 同步写盘                     |
| agents/routes 重启丢失            | SQLite `agents` / `routes` 表持久化 + 启动水合 |
| 协议转换错误                      | `protocol.rs` 单元测试 + Gateway 集成用例      |
| 端口配置错误                      | 启动日志明确监听地址                           |
| 未鉴权 Gateway 被滥用             | 默认 `auth_enabled` + localhost 绑定           |
