# 数据交接（platform ↔ engine）

两仓库目录互不读写，交接通过**文件**完成。下方 `<platform>`、`<engine>` 为两仓库根目录；
platform 交接目录为 `backend/data/`（快照、推荐结果、演示数据）。

契约的单一来源是 engine 的 `contracts/v1/`；platform 的 fixture 副本由
`scripts/check-contract-sync.sh` 维护。

## 交接物

| 交接 | 方向 | 位置 / 命令 |
|---|---|---|
| 数据快照（engine 训练/推理输入） | platform → engine | `<platform>/backend/data/snapshots/<run_id>/` → `<engine>/dataset/platform_snapshot/<run_id>/` |
| 推荐主文件 | engine → platform | `<engine>/model/recommendations.json` → `<platform>/backend/data/recommendations.json` |
| 推荐旁挂信封（可选） | engine → platform | `<engine>/model/recommendations.meta.json` → `<platform>/backend/data/recommendations.meta.json` |
| 运行摘要（可度量/可运维） | engine → platform | `<engine>/model/run_summary.json` → `<platform>/backend/data/run_summary.json` |
| 模拟数据（仅演示） | engine → platform | `<engine>/dataset/sim` → `<platform>/backend/data/sim`，随后 `demo_seed` |

> 交接物是**推荐结果列表**，不是模型权重——platform 不做模型推理，模型只留在 engine。

## 一键刷新（推荐）

```bash
# 在 platform 仓库根目录执行（engine 默认取 ../edurec-engine）
bash scripts/handoff.sh               # 导出 → 校验快照 → 训练（默认确定性）→ 推理 → 校验产物 → 导入
bash scripts/handoff.sh --infer-only  # 复用已有当前 TOWER_KIND 的模型，只导出 → 推理 → 导入
bash scripts/handoff.sh --rollback    # 回滚：复用已保存的 deterministic 模型，导出 → 推理 → 导入

# 多峰多兴趣（可灰度）：
TOWER_KIND=multi_interest MULTI_INTEREST_K=4 bash scripts/handoff.sh
TOWER_KIND=multi_interest MULTI_INTEREST_K=4 MULTI_INTEREST_ROLLOUT_PERCENT=10 \
  bash scripts/handoff.sh              # 10% 用户多兴趣，其余用户走 deterministic 回退
```

脚本与下方手动步骤一一对应。可用环境变量覆盖：
`ENGINE_ROOT` / `CONFIG_PATH` / `SNAPSHOT_DIR` / `BASE_URL` / `ADMIN_USER` / `ADMIN_PASS` /
`MODEL_ROOT` / `TOWER_KIND` / `MULTI_INTEREST_K` / `MULTI_INTEREST_ROLLOUT_PERCENT` /
`MULTI_INTEREST_ROLLOUT_SEED` / `FALLBACK_TOWER_KIND`。
第 ⑥ 步经 HTTP 导入，需先启动后端服务器。

模型按类型分目录保存：`$MODEL_ROOT/<tower_kind>/semantic_recall.pt`（默认
`<engine>/model/deterministic/` 与 `<engine>/model/multi_interest/`），推荐主文件、信封与
`run_summary.json` 仍写在 `$MODEL_ROOT/` 根目录（默认 `<engine>/model/`）。切换/回滚模型
不会互相覆盖 checkpoint；旧版单槽位 `model/semantic_recall.pt` 在类型匹配时会自动迁移。

灰度/回滚语义：

- `TOWER_KIND=multi_interest` 且 `MULTI_INTEREST_ROLLOUT_PERCENT=100`：全量多兴趣；
- 比例在 `(0,100)`：按 `sha256(seed:user_id)` 稳定分桶，命中用户走多兴趣，其余走
  `fallback` 模型；同一用户在同一 seed/percent 下结果稳定可复现；
- 比例 `0` 或 `--rollback`：全量走确定性模型（回滚）；
- 管理后台运行记录展示 `recall_method`、`multi_interest_k`、`rollout_mode/percent`、
  `reason_coverage` 与 `diagnostics`（兴趣诊断/模型分流/离线指标摘要）；
- 推荐信封 `reasons` 与主文件逐条对齐，前端卡片直接展示推荐理由（多兴趣为
  「匹配第 k 个兴趣方向：与《历史资源》相关」）。

## 手动步骤（等价参考）

```bash
# ① platform：导出平台真实数据快照 → backend/data/snapshots/<run_id>/
cd <platform>/backend
CONFIG_PATH=configs/config.yaml go run ./cmd/export_snapshot

# ② 校验快照并交给 engine
<engine>/.venv/bin/python <engine>/contracts/v1/validate.py snapshot \
  data/snapshots/<run_id>
rm -rf <engine>/dataset/platform_snapshot/<run_id>
cp -r data/snapshots/<run_id> <engine>/dataset/platform_snapshot/<run_id>

# ③ engine：训练 + 全量推理（必须在 engine 仓库根目录）
cd <engine>
# 确定性基线
.venv/bin/python -m scripts.train_semantic \
  --data-source platform --snapshot-dir dataset/platform_snapshot/<run_id> \
  --tower-kind deterministic --model-dir model/deterministic
.venv/bin/python -m scripts.run_batch_infer \
  --data-source platform --snapshot-dir dataset/platform_snapshot/<run_id> \
  --model-dir model/deterministic --out-dir model

# 多峰多兴趣（可训练到独立目录，不覆盖确定性模型）
.venv/bin/python -m scripts.train_semantic \
  --data-source platform --snapshot-dir dataset/platform_snapshot/<run_id> \
  --tower-kind multi_interest --multi-interest-k 4 --model-dir model/multi_interest
.venv/bin/python -m scripts.run_batch_infer \
  --data-source platform --snapshot-dir dataset/platform_snapshot/<run_id> \
  --model-dir model/multi_interest --out-dir model \
  --rollout-percent 10 --fallback-model-dir model/deterministic

# ④ 校验产物并回传
.venv/bin/python contracts/v1/validate.py recommendations \
  model/recommendations.json --envelope model/recommendations.meta.json
cp model/recommendations.json <platform>/backend/data/recommendations.json
cp model/recommendations.meta.json <platform>/backend/data/recommendations.meta.json
cp model/run_summary.json <platform>/backend/data/run_summary.json

# ⑤ platform：导入缓存表（管理员登录后）
# POST /api/v1/admin/recommendations/import
```

`--data-source` 在训练/推理入口都是**必填**；只有 `platform` 轨道可以导入 platform。
不带该参数会直接报用法错误，不会再出现「用 MOOCCube 产物导入、skipped_users 接近全量」的静默事故。

## 契约校验

| 校验点 | 命令 | 失败后果 |
|---|---|---|
| 快照 | `python contracts/v1/validate.py snapshot <dir>` | `handoff.sh` 中止，不训练 |
| 推荐主文件 + 信封 | `python contracts/v1/validate.py recommendations <file> --envelope <meta>` | `run_batch_infer` / `handoff.sh` 中止，不交付 |
| 两侧 fixture 同步 | `bash scripts/check-contract-sync.sh` | 提示先改 engine 契约再 `--update` |

校验器检查：BOM、UTF-8、`contract_version`、`files_sha256`、CSV 必需列/类型/行数、
推荐主文件的键/值类型、非负、去重、顶层无兄弟字段，以及信封 `scores`/`reasons`
与主文件长度一一对应。

## 服务语义

- 单用户结果为空或用户不在平台库 → 导入跳过该用户，保留其旧缓存行。
- 整份文件为空或导入失败 → 缓存不变，服务继续返回旧结果或热门兜底。
- 用户新行为/新资源在下一次完整刷新后生效（batch 时效口径）。
- 冷启动用户也在快照里；engine 为无行为用户输出热门兜底。

## 演示数据（不要与真实数据混用）

```bash
bash scripts/seed.sh            # 把 engine 的 dataset/sim 拷到 backend/data/sim 并播种
```

sim 轨道的用户/资源 ID 与平台真实库无关，**只用于离线演示/测试**；
`data/recommendations.json` 若来自 sim 轨道，导入真实库时只会命中极少数 ID。
生产/演示真实数据请走 `bilibili.sh` + `mock-users.sh` + `handoff.sh`。
