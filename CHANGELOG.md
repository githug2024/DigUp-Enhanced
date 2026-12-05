# Changelog

## Unreleased — 全局内容指纹去重 (global content de-duplication)

### 数据模型变化（v5 → v6，不可逆，迁移前自动备份）

新表与字段（详见 `Sources/DigUpKit/IndexStore.swift` 的 `create()` / `migrateContent()`）：

- 新增 `content` 表：`id PK`、`content_hash BLOB NOT NULL UNIQUE`（16 字节 XXH3-128）、`hash_algo TEXT`（`'xxh3-128'` 或 `'migrated'`）、`size INTEGER`、`created_at INTEGER`。
- `files` 新增 `content_id INTEGER REFERENCES content(id)`（一个文件指向它字节所属的内容）。
- `segments` 新增 `content INTEGER REFERENCES content(id)`（内容片段挂在 `content` 上；`file` 列保留为「主路径」）。
- 新增索引 `files_content`、`segments_content`。

### 迁移与回滚

- 旧库（`user_version < 6`）打开时自动迁移到 v6。
- **迁移前自动备份**：`index.sqlite` → `index.sqlite.bak`（先把 WAL `checkpoint(TRUNCATE)` 折入主文件，再整文件复制）。已有 `.bak` 时不覆盖。
- 迁移**不读文件内容**：为每个旧文件建一条 `hash_algo = 'migrated'` 的占位 `content`（哈希由文件 id 派生，唯一），保证迁移可中断、可重入、不会因单个文件不可读而失败；旧数据搜索与路径完全不变。
- **回滚**：迁移在单个事务内，失败自动 `ROLLBACK` 到迁移前状态；也可直接删掉 `index.sqlite`，把 `index.sqlite.bak` 改回 `index.sqlite` 后用旧版 DigUp 打开。

### 指纹（XXH3-128）

- 默认对内容做流式 XXH3-128 指纹（1–4 MB/块，可取消），实现 `Sources/DigUpKit/ContentHash.swift`。
- 依赖官方 [Cyan4973/xxHash](https://github.com/Cyan4973/xxHash) v0.8.3（BSD-2-Clause），由 `scripts/fetch-vendor.sh` 下载到 `Vendor/xxhash/`，按 git blob SHA 校验（`scripts/notes-xxhash.md` 说明为何用 blob SHA 而非内容 SHA-256）。
- `Package.swift` 新增 `CxxHash` target；DigUpKit 通过 `import CxxHash` 调用 `XXH3_128bits`。

### 扫描与去重行为

- `Indexer.sync` 对「新路径 + 新 inode」的文件先算指纹：命中已有 `content` 则复用（`dedup_hits`，不重嵌入），否则新建 `content` 待嵌入。
- 幂等：重复扫描不新增 `content`/`segments`。
- 删除时清理孤儿 `content`（无任何路径指向的内容及其片段）。
- 并发：`content_hash` 唯一约束 + `ON CONFLICT DO NOTHING`，两个扫描器同时写入同一内容时收敛为一条，不报约束冲突。
- `IndexOptions` 新增 `dedupEnabled`（默认 `true`）与 `hashBlockBytes`（默认 4 MB）。

### 搜索与接口

- 结果默认按 `content` 去重；每个命中新增 `paths: [String]`（该内容所有路径，主路径在前）。
- CLI `digup search` 新增 `--show-duplicates`：恢复旧行为（一条路径一条结果）。
- search-service（MCP）`search` 请求新增 `show_duplicates` 布尔开关；命中 JSON 新增 `paths` 字段。
- 既有字段（`path`、`kind`、`segment_id`、`score`、`modified`、`size`、`info`、`z`、`cosine`、`keyword_rank`、`loc`、`loc_end`、`focus`、`excerpt`）全部保留，仅新增 `paths`——向后兼容。

### 测试与文档

- `Tests/DigUpKitTests/ContentDedupTests.swift`：覆盖 §11 的去重嵌入、移动识别、修改识别、幂等、迁移、流式哈希、并发收敛（用 `FakeEmbedder`，无需模型）。
- `scripts/notes-xxhash.md`：xxHash 集成说明与 macOS 构建接线注意。

### 回滚 / 回退要点（给运维）

1. 数据回滚：见上「迁移与回滚」。
2. 行为回退（不删数据、退回每文件独立索引）：把 `IndexOptions.dedupEnabled` 设为 `false`（CLI 尚未暴露，代码层可设），或临时用 `--show-duplicates` 保持旧搜索结果展示。
3. 构建：需要重新运行 `scripts/fetch-vendor.sh` 拉取 xxHash；macOS 构建目前**不会**自动跑该脚本（见 `scripts/notes-xxhash.md`），需手工接线后 `swift build`。
