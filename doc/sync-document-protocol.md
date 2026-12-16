# SSH Sync 同步文档明文协议规范（v1 现状与 v2 主机分组升级方案）

本文档定义 `ssh-tool-server` 端到端加密同步体系中，客户端在本地加密、通过 [`/api/v1/sync/document`](./api-v1.md#6-同步文档-sync-document) 传输的**明文同步文档格式、加密信封约定、v1 分组同步边界**以及**支持主机分组同步的 v2 升级方案**。

> 服务端 HTTP 接口与错误码说明见 [API 文档（docs/api-v1.md）](./api-v1.md)。

---

## 1. 服务端边界与信封约束

`ssh-tool-server` 是零知识（内容无关）的密文存储服务端：

- 服务端**不持有**用户的 Vault 密钥，**不解密、不解析** `ciphertext` 中的任何 SSH 主机、隧道或分组明文；
- 服务端仅校验外层加密信封格式、SHA-256 摘要、账号配额、`keyVersion` 一致性与 `If-Match` 乐观锁版本号；
- 协议代码唯一出处：[shared/protocol.ts](../shared/protocol.ts) 与 [server/utils/vault-envelope.ts](../server/utils/vault-envelope.ts)。

### 1.1 文档信封（`PUT /api/v1/sync/document`、`POST /api/v1/vault/rotate`）

| 字段 | 服务端校验规则 | 说明 |
|---|---|---|
| `schemaVersion` | 整数，`1 ~ 1000` | 明文文档版本号；服务端仅做存储与原样返回，不解释其业务含义 |
| `keyVersion` | 整数，`1 ~ 4,294,967,295` | 必须与云端当前 Vault 的 `keyVersion` 一致（轮换时必须为当前值 + 1） |
| `algorithm` | 固定字面量 `"AES-256-GCM"` | 不接受其他算法名 |
| `nonce` | Base64 字符串（长度 `4 ~ 128`），解码后不超过 `32` 字节 | 客户端实际固定使用 `12` 字节随机 Nonce |
| `ciphertext` | Base64 字符串（长度 `>= 4`），解码后不超过账号文档配额 | 默认配额 `2 MiB`（`2,097,152` 字节），管理员可按用户上调至最大 `20 MiB` |
| `ciphertextHash` | 64 位小写十六进制（`/^[a-f0-9]{64}$/`） | 必须等于 `ciphertext` Base64 解码后原始字节的 SHA-256 摘要 |

### 1.2 密钥信封（`POST /api/v1/vault`、`PUT /api/v1/vault/key-envelope`）

| 字段 | 服务端校验规则 |
|---|---|
| `keyVersion` | 创建时固定为 `1`；更新时与云端一致；轮换时为当前值 `+ 1` |
| `passwordWrappedKey` / `recoveryWrappedKey` | Base64 字符串（长度 `4 ~ 4096`），解码后不超过 `2048` 字节 |
| `passwordWrapNonce` / `recoveryWrapNonce` | Base64 字符串（长度 `4 ~ 128`），解码后不超过 `32` 字节 |
| `kdfSalt` | Base64 字符串（长度 `4 ~ 256`），解码后不超过 `64` 字节 |
| `kdfParameters` | 严格对象：`algorithm: "argon2id"`、`memory: 8192..1048576`（KiB）、`iterations: 1..20`、`parallelism: 1..16` |

> **关键结论**：服务端已原生支持 `schemaVersion` 为 `1 ~ 1000` 的任意整数与任意明文 JSON 结构。**将客户端同步文档从 v1 升级到 v2 以支持主机分组，不需要修改服务端代码或数据库表结构。**

---

## 2. 端到端加密与密钥信封规范（SPM1）

跨端互通客户端（桌面端、Flutter/Rust 端、鸿蒙端、TUI 端）共用以下密码学约定：

### 2.1 密码学参数

| 项目 | 约定值 |
|---|---|
| Vault 数据密钥 | 随机 32 字节（256-bit） |
| 密码 KDF | Argon2id（RFC 9106），默认 `memory = 65536` KiB（64 MiB）、`iterations = 3`、`parallelism = 1`、输出 `32` 字节、`salt = 16` 字节 |
| 恢复密钥格式 | `SPM1-<43位 base64url(无填充)>-<12位大写十六进制校验>`（共 61 字符） |
| 恢复密钥校验 | `SHA-256(ASCII("SPM1") \|\| raw32)` 十六进制小写取前 12 位并转大写 |
| 恢复 KEK 派生 | `HKDF-SHA256(ikm = raw32, salt = 空, info = "ssh-port-mapper/recovery-kek/v1", len = 32)` |
| 对称加密 | `AES-256-GCM`，`12` 字节随机 Nonce，`16` 字节 Tag 拼接在密文尾部（`ciphertext \|\| tag`） |
| 密文摘要 | `ciphertextHash = hex_lower(SHA-256(ciphertext \|\| tag))` |

### 2.2 AAD 编码规则

AAD 采用 UTF-8 字节长度前缀拼接，格式为：

```text
<domain>|<utf8字节长度>:<字段1>|<utf8字节长度>:<字段2>...
```

| 用途 | 域字符串与字段顺序 |
|---|---|
| 密码包裹 Vault 密钥 | `ssh-port-mapper/vault-key/password/v1\|<len>:<keyVersion>` |
| 恢复密钥包裹 Vault 密钥 | `ssh-port-mapper/vault-key/recovery/v1\|<len>:<keyVersion>` |
| 同步文档加密 | `ssh-port-mapper/sync-document/v1\|<len>:<vaultId>\|<len>:<schemaVersion>\|<len>:<keyVersion>` |

注意：

1. `schemaVersion`、`keyVersion` 按十进制字符串传入（例如 `"1"`、`"2"`）。
2. **`schemaVersion` 参与文档 AAD 认证**：外层信封中的 `schemaVersion` 与明文 JSON 顶层的 `schemaVersion` 必须一致；解密时应使用外层信封的 `schemaVersion` 构造 AAD，解密后再核对明文顶层 `schemaVersion` 与外层一致。

---

## 3. 现行规范：SyncDocument v1（`schemaVersion = 1`）

### 3.1 明文 JSON 结构

明文为 UTF-8（无 BOM）JSON 对象。序列化前各数组按实体 `id` 字典序稳定排序，便于跨同步周期判等与避免无效上传。

```json
{
  "schemaVersion": 1,
  "updatedAt": "2026-08-15T00:00:00.000Z",
  "preferences": {
    "syncPasswords": false,
    "syncPrivateKeys": false
  },
  "servers": [
    {
      "profile": {
        "id": "550e8400-e29b-41d4-a716-446655440000",
        "name": "prod-api-01",
        "host": "10.0.0.10",
        "port": 22,
        "username": "root",
        "authType": "password",
        "hostFingerprint": "SHA256:...",
        "keepalive": 30
      },
      "secrets": {
        "password": "可选，仅 syncPasswords=true 时携带"
      }
    }
  ],
  "tunnels": [
    {
      "id": "660e8400-e29b-41d4-a716-446655440000",
      "name": "redis-local",
      "serverId": "550e8400-e29b-41d4-a716-446655440000",
      "groupId": "770e8400-e29b-41d4-a716-446655440000",
      "type": "local",
      "listenHost": "127.0.0.1",
      "listenPort": 16379,
      "destHost": "127.0.0.1",
      "destPort": 6379,
      "destServerId": "",
      "autoReconnect": true,
      "enabled": false
    }
  ],
  "groups": [
    {
      "id": "770e8400-e29b-41d4-a716-446655440000",
      "name": "生产环境",
      "color": "#4F8CFF"
    }
  ]
}
```

### 3.2 字段约束

- **顶层字段**（严格对象，不允许未定义键）：
  - `schemaVersion`：固定 `1`；
  - `updatedAt`：ISO-8601 UTC 时间戳；
  - `preferences`：`{ syncPasswords: boolean, syncPrivateKeys: boolean }`；
  - `servers`：数组，上限 `5000` 条；
  - `tunnels`：数组，上限 `10000` 条；
  - `groups`：数组，上限 `2000` 条。
- **`servers[].profile`**（严格 8 字段，**不含 `groupId`**）：
  - `id`：UUID；
  - `name`：非空字符串；
  - `host`：非空主机名或 IP；
  - `port`：整数 `1 ~ 65535`；
  - `username`：非空字符串；
  - `authType`：`"password" | "key" | "agent"`；
  - `hostFingerprint`：字符串（可为空串 `""`）；
  - `keepalive`：整数 `0 ~ 3600`（秒）。
- **`servers[].secrets`**（可选）：
  - `password` / `passphrase`：仅在 `syncPasswords === true` 时上传；
  - `privateKey`：仅在 `syncPrivateKeys === true` 时上传，体积上限 `256 KiB`；若出现 `privateKey`，必须同时提供 `privateKeyEncoding: "base64"`、`privateKeyFormat: "openssh" | "pem"`、`privateKeyFingerprint: "SHA256:..."`。
- **`groups[]`**（严格 3 字段）：
  - `id`：UUID；
  - `name`：非空字符串；
  - `color`：必填 6 位十六进制颜色 `/^#[0-9a-fA-F]{6}$/`。
- **`tunnels[]`**：
  - `serverId` 必须引用 `servers[].profile.id` 中存在的记录；
  - `groupId` 为 `string | null`，非 `null` 时必须引用 `groups[].id` 中存在的记录；
  - `type` 为 `"local" | "remote" | "dynamic" | "relay"`；当 `type === "relay"` 时，`destServerId` 必须引用存在的 `servers[].profile.id`。
- **唯一性**：`servers`、`tunnels`、`groups` 各自集合内 `id` 不得重复。

### 3.3 v1 中的分组同步边界（为什么主机分组不能同步）

| 配置项 | v1 是否同步 | 说明 |
|---|---|---|
| 分组列表 `groups[]`（`id` / `name` / `color`） | **同步** | 分组的增删改名和颜色会跨设备同步 |
| 端口转发分组 `tunnels[].groupId` | **同步** | 原始桌面端工具中，分组归属在端口转发规则上 |
| **主机所属分组（Host → Group 关联）** | **不同步** | `servers[].profile` 中**没有 `groupId` / `group` 字段** |
| 分组本地排序 `order` 等客户端专有属性 | **不同步** | 仅保存在各设备本地数据库 |

**根因与兼容性限制**：

1. `SyncDocumentV1` 最初面向 SSH 端口映射桌面端设计，其分组仅用于归类端口转发（`tunnels[].groupId`），主机配置 `servers[].profile` 中未设计分组归属字段。
2. 桌面端与严格校验客户端对 `servers[].profile` 使用 `z.strictObject`（拒绝未知键）。**不得在 `schemaVersion = 1` 下直接向 `servers[].profile` 添加 `groupId`**：
   - 严格模式的老客户端会直接拒绝解析整份文档；
   - 宽松模式的老客户端在下次上传时会剥离或覆盖 `groupId`，导致主机分组在多设备间反复丢失。

---

## 4. 升级方案草案：SyncDocument v2（`schemaVersion = 2`，支持主机分组同步）

本节定义向后安全、零服务端改动的 `schemaVersion = 2` 升级规范，用于在跨端同步中正式承载**主机与分组的归属关系**。

### 4.1 协议变更点

相对于 v1，v2 仅做最小必要增量变更：

1. **版本号升级**：
   - 外层信封 `schemaVersion` 设为 `2`；
   - 明文顶层 `schemaVersion` 设为 `2`；
   - 文档加密 AAD 中的 `<schemaVersion>` 字段使用 `"2"`（域字符串保持 `ssh-port-mapper/sync-document/v1` 不变，避免变更 Vault 解包或引入额外域分支）。
2. **`servers[].profile` 新增 `groupId` 字段**：
   - 类型：`string | null`（UUID v4 或 `null`；无分组时必须显式写为 `null`，不要省略键，以保持序列化确定性）。
   - 示例：

```json
{
  "schemaVersion": 2,
  "updatedAt": "2026-12-16T00:00:00.000Z",
  "preferences": {
    "syncPasswords": false,
    "syncPrivateKeys": false
  },
  "servers": [
    {
      "profile": {
        "id": "550e8400-e29b-41d4-a716-446655440000",
        "name": "prod-api-01",
        "host": "10.0.0.10",
        "port": 22,
        "username": "root",
        "authType": "password",
        "hostFingerprint": "SHA256:...",
        "keepalive": 30,
        "groupId": "770e8400-e29b-41d4-a716-446655440000"
      }
    }
  ],
  "tunnels": [],
  "groups": [
    {
      "id": "770e8400-e29b-41d4-a716-446655440000",
      "name": "生产环境",
      "color": "#4F8CFF"
    }
  ]
}
```

3. **引用完整性约束扩展**：
   - 当 `servers[].profile.groupId !== null` 时，该 `groupId` **必须**存在于同一文档的 `groups[].id` 中；
   - 客户端删除某个分组时，必须同时把引用该分组的所有 `servers[].profile.groupId` 与 `tunnels[].groupId` 置为 `null`，避免写出悬空引用。
4. **字段语义约束（统一用 `groupId`，不用分组名字符串）**：
   - 线上协议只存 `groupId`（UUID 引用），不把分组名冗余写入 `profile`；分组重命名后所有主机的归属自动保持一致，不会断链或产生重复分组。

### 4.2 客户端本地模型映射规则

不同客户端的本地主机表结构存在差异，接入 v2 时遵循以下映射规则：

| 客户端本地存储形态 | 上行序列化（Local → Wire v2） | 下行写回（Wire v2 → Local） |
|---|---|---|
| 本地主机表已有 `groupId: string \| null` 外键（如鸿蒙端、TUI 端） | 直接写出 `profile.groupId`；若指向不存在的分组则归一为 `null` | 直接写回 `host.groupId = profile.groupId`（不再对新主机写死 `null`，也不再忽略远端变更） |
| 本地主机表用分组名字符串 `group: string`（如 Flutter/Rust 端） | 空字符串 → `null`；非空名称先在 `groups[]` 中按名称匹配 `id`，若不存在则自动补建一条 `HostGroup`（新 UUID + 默认色）再引用其 `id`；**推荐优先给本地主机表补充 `group_id` 列**，避免同名歧义 | 通过 `profile.groupId` 在 `groups[]` 中查找对应分组名写回 `host.group`（`null` 或未命中写 `""`）；分组被远端重命名时同步更新关联主机的显示分组名 |

### 4.3 三方合并与冲突处理规则

1. **字段级合并**：
   - 将 `servers[].profile.groupId` 纳入主机三方合并（`base / local / remote`），规则与 `name`、`port` 等普通字段一致：
     - 仅一端修改 → 自动采纳修改端；
     - 两端同时将同一主机移入不同分组 → 产生字段级冲突（例如 `server:<id>:groupId`），UI 展示对应的分组名称（`null` 显示为“未分组”）供用户选择“保留本机 / 使用云端”。
2. **删除与修改并发的引用修复**：
   - 场景：设备 A 删除分组 `G`，设备 B 同时把主机 `H` 移入分组 `G`。
   - 合并结束后执行一次引用一致性收敛：若某条 `server.profile.groupId`（或 `tunnel.groupId`）指向的分组不在最终 `merged.groups` 中，统一收敛为 `null`，保证最终上传文档通过引用完整性校验。
3. **v1 → v2 内存升级**：
   - v2 客户端读取到远端 `schemaVersion = 1` 的文档时，在内存中将其规范化为 v2：为每个 `servers[].profile` 补齐 `groupId: null`（若本地基线也是 v1，基线中同样补齐 `groupId: null`）。
   - 注意：首次从 v1 升级到 v2 合并时，如果某台主机在本地已有分组、远端 v1 为 `null` 且基线 v1 为 `null`，按三方合并规则（`base == remote == null`, `local != base`）会自动保留并上传本地分组归属，不会被远端 v1 的空值清空。

### 4.4 跨版本兼容与灰度发布策略

#### 老版本（v1）客户端面对云端 v2 文档的行为

现有 v1 客户端均已具备版本保护机制：

- 当云端返回 `schemaVersion > 1` 时，老版本客户端会**拒绝写入 / 进入只读提示状态**，引导用户升级应用，**不会**用低版本 v1 文档覆盖云端并破坏主机分组数据。

#### 推荐两阶段上线路径

为了避免多设备用户在只升级了一台设备时，其他未升级设备立即被锁在只读状态，建议客户端按两阶段上线：

1. **阶段 1（兼容读取，按云端版本写回）**：
   - 所有客户端先发版支持解析和合并 `schemaVersion = 1` 与 `schemaVersion = 2`；
   - 当云端文档还是 v1 时，默认仍按 v1 写出（或仅在用户显式开启“启用主机分组同步 / 升级同步格式到 v2”时才升级写出 v2）；
   - 一旦云端文档已经是 v2，则自动以 v2 写出。
2. **阶段 2（全端默认写出 v2）**：
   - 确认桌面端、Flutter 端、鸿蒙端、TUI 端均已发布支持 v2 的版本后，切换为默认写出 `schemaVersion = 2`。

#### 历史版本回滚注意

- 调用 `POST /api/v1/sync/revisions/{revision}/restore` 回滚到旧历史时，服务端会保留该历史版本当时的 `schemaVersion`（可能是 `1`）。
- 支持 v2 的客户端必须保留对 v1 历史文档的读取与内存中升级能力。

---

## 5. 落地检查清单

### 服务端（`ssh-tool-server`）

- [x] `encryptedDocumentEnvelopeSchema` 已允许 `schemaVersion` 为 `1 ~ 1000` 整数；
- [x] `sync_documents` 与 `sync_revisions` 表已持久化 `schema_version` 列；
- [x] `GET /sync/document`、`PUT /sync/document`、`GET /sync/revisions`、`POST /sync/revisions/{revision}/restore`、`POST /vault/rotate` 均原样透传 `schemaVersion`；
- [x] **无需任何服务端代码修改或数据库迁移**。

### 各客户端（跨端升级到 v2 时）

- [ ] 协议常量：支持 `SCHEMA_VERSION = 2`，并兼容读取 `schemaVersion = 1`；
- [ ] AAD 校验：加解密按文档对应的 `schemaVersion` 拼装 AAD，且校验信封与明文 `schemaVersion` 一致；
- [ ] Schema 校验：`servers[].profile` 支持 `groupId: string | null`，新增 `profile.groupId` 引用完整性校验；
- [ ] 序列化与合并：将 `profile.groupId` 纳入序列化、三方合并、冲突展示和删除分组时的引用清理；
- [ ] 本地落库：下行写回主机时更新本地主机分组关系（不再丢弃或写死 `null`）；
- [ ] 回归测试：覆盖 v1 读入升级、v2 往返序列化、分组改名/删除联动、并发改分组冲突、以及老版本拒绝覆盖场景。
