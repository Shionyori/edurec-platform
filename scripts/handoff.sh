#!/usr/bin/env bash
# =============================================================================
# handoff.sh — 一轮推荐刷新（platform -> engine -> platform）
#
# 把「导出 -> 训练 -> 推理 -> 导入」整条离线交接链路固化为一条命令，
# 与 docs/guides/data-handoff.md 的手动步骤一一对应。平台只认「CSV 快照进、
# 排名 ID 列表出」这一对契约，engine 内部算法（如语义双塔/多峰多兴趣）不可见，
# 换算法或模型时本脚本无需改动。
#
# 前置条件：
#   1. 后端服务器已启动（第 6 步经 HTTP 导入，需管理员账号）
#   2. engine 已安装依赖（.venv 存在，即已 pip install -e .[dev]）
#
# 用法：
#   bash scripts/handoff.sh                 # 完整一轮（默认 tower_kind=deterministic）
#   bash scripts/handoff.sh --infer-only    # 复用当前 TOWER_KIND 的模型，只导出 + 推理 + 导入
#   bash scripts/handoff.sh --rollback      # 回滚：用已保存的 deterministic 模型推理并导入
#   TOWER_KIND=multi_interest bash scripts/handoff.sh   # 启用多峰多兴趣
#   TOWER_KIND=multi_interest MULTI_INTEREST_ROLLOUT_PERCENT=10 bash scripts/handoff.sh
#                                           # 多兴趣灰度 10%，其余用户走 deterministic 回退
#
# 可用环境变量覆盖：
#   ENGINE_ROOT                    engine 仓库根目录（默认 ../edurec-engine）
#   CONFIG_PATH                    后端配置（默认 configs/config.yaml，相对 backend/）
#   SNAPSHOT_DIR                   快照输出目录（默认 data/snapshots，相对 backend/）
#   BASE_URL                       后端地址（默认 http://localhost:8080）
#   ADMIN_USER                     管理员账号（默认 demo_admin）
#   ADMIN_PASS                     管理员密码（默认 demo123456）
#   MODEL_ROOT                     模型/产物根目录（默认 $ENGINE_ROOT/model）；
#                                  模型按 tower 存在 $MODEL_ROOT/<tower_kind>/，产物在根目录
#   TOWER_KIND                     deterministic | multi_interest（默认 deterministic）
#   MULTI_INTEREST_K               多兴趣兴趣头数 K（默认 4）
#   MULTI_INTEREST_ROLLOUT_PERCENT 多兴趣灰度比例 0-100（默认 100；<100 时自动准备回退模型）
#   MULTI_INTEREST_ROLLOUT_SEED    用户分桶稳定种子（默认 0）
#   FALLBACK_TOWER_KIND            灰度回退模型类型（默认 deterministic）
# =============================================================================
set -euo pipefail

# ---- 路径与参数 -------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLATFORM_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
BACKEND_DIR="$PLATFORM_ROOT/backend"

ENGINE_ROOT="${ENGINE_ROOT:-$PLATFORM_ROOT/../edurec-engine}"
ENGINE_PYTHON="$ENGINE_ROOT/.venv/bin/python"
# engine 仓库搬动后，editable install 的 .pth 可能仍指向旧路径。直接注入
# src 目录，既不依赖旧 venv 的安装路径，也不会影响正常安装的环境。
export PYTHONPATH="$ENGINE_ROOT/src${PYTHONPATH:+:$PYTHONPATH}"
CONFIG_PATH="${CONFIG_PATH:-configs/config.yaml}"
SNAPSHOT_DIR="${SNAPSHOT_DIR:-data/snapshots}"
BASE_URL="${BASE_URL:-http://localhost:8080}"
ADMIN_USER="${ADMIN_USER:-demo_admin}"
ADMIN_PASS="${ADMIN_PASS:-demo123456}"

MODEL_ROOT="${MODEL_ROOT:-$ENGINE_ROOT/model}"
TOWER_KIND="${TOWER_KIND:-deterministic}"
MULTI_INTEREST_K="${MULTI_INTEREST_K:-4}"
MULTI_INTEREST_ROLLOUT_PERCENT="${MULTI_INTEREST_ROLLOUT_PERCENT:-100}"
MULTI_INTEREST_ROLLOUT_SEED="${MULTI_INTEREST_ROLLOUT_SEED:-0}"
FALLBACK_TOWER_KIND="${FALLBACK_TOWER_KIND:-deterministic}"

INFER_ONLY=0
ROLLBACK=0
for arg in "$@"; do
  case "$arg" in
    --infer-only) INFER_ONLY=1 ;;
    --rollback) ROLLBACK=1 ;;
    -h|--help) sed -n '2,39p' "$0"; exit 0 ;;
    *) echo "未知参数: $arg" >&2; exit 2 ;;
  esac
done

# ---- 工具函数 ---------------------------------------------------------------
log() { echo "[handoff] $*"; }
die() { echo "[handoff] 错误: $*" >&2; exit 1; }

if [ "$ROLLBACK" -eq 1 ]; then
  TOWER_KIND="deterministic"
  INFER_ONLY=1
  # 回滚不受残留灰度环境变量影响，强制全量确定性模型
  MULTI_INTEREST_ROLLOUT_PERCENT=100
fi

case "$TOWER_KIND" in
  deterministic|multi_interest) ;;
  *) die "TOWER_KIND 必须是 deterministic 或 multi_interest，实际: $TOWER_KIND" ;;
esac
case "$FALLBACK_TOWER_KIND" in
  deterministic|multi_interest) ;;
  *) die "FALLBACK_TOWER_KIND 必须是 deterministic 或 multi_interest，实际: $FALLBACK_TOWER_KIND" ;;
esac
case "$MODEL_ROOT" in
  /*) ;;
  *) MODEL_ROOT="$ENGINE_ROOT/$MODEL_ROOT" ;;
esac
MODEL_DIR="$MODEL_ROOT/$TOWER_KIND"
FALLBACK_MODEL_DIR="$MODEL_ROOT/$FALLBACK_TOWER_KIND"

# ---- 前置检查 ---------------------------------------------------------------
[ -d "$ENGINE_ROOT" ] || die "engine 目录不存在: $ENGINE_ROOT（可用 ENGINE_ROOT 覆盖）"
[ -x "$ENGINE_PYTHON" ] || die "engine 依赖未安装: $ENGINE_ROOT/.venv/bin/python（先 cd $ENGINE_ROOT && pip install -e .[dev]）"
"$ENGINE_PYTHON" -c "import engine" >/dev/null 2>&1 || die "engine 包不可导入；请运行：cd $ENGINE_ROOT && .venv/bin/python -m pip install -e . --no-deps"
[ -f "$ENGINE_ROOT/contracts/v1/validate.py" ] || die "engine 缺少契约校验器: $ENGINE_ROOT/contracts/v1/validate.py"
[ -d "$BACKEND_DIR" ] || die "backend 目录不存在: $BACKEND_DIR"

"$ENGINE_PYTHON" -c 'import sys; x=float(sys.argv[1]); sys.exit(0 if 0 <= x <= 100 else 1)' \
  "$MULTI_INTEREST_ROLLOUT_PERCENT" \
  || die "MULTI_INTEREST_ROLLOUT_PERCENT 必须在 [0, 100] 内: $MULTI_INTEREST_ROLLOUT_PERCENT"
ROLLOUT_ENABLED=0
if "$ENGINE_PYTHON" -c 'import sys; sys.exit(0 if float(sys.argv[1]) < 100 else 1)' \
  "$MULTI_INTEREST_ROLLOUT_PERCENT"; then
  if [ "$TOWER_KIND" != "multi_interest" ]; then
    die "MULTI_INTEREST_ROLLOUT_PERCENT < 100 仅支持 TOWER_KIND=multi_interest"
  fi
  ROLLOUT_ENABLED=1
fi

log "模型配置: tower_kind=$TOWER_KIND model_dir=$MODEL_DIR" \
  "multi_interest_k=$MULTI_INTEREST_K rollout=${MULTI_INTEREST_ROLLOUT_PERCENT}%"

train_model() {
  local kind="$1"
  local -a args=(--data-source platform
                 --snapshot-dir "dataset/platform_snapshot/$run_id"
                 --model-dir "$MODEL_ROOT/$kind"
                 --tower-kind "$kind")
  if [ "$kind" = "multi_interest" ]; then
    args+=(--multi-interest-k "$MULTI_INTEREST_K")
  fi
  ( cd "$ENGINE_ROOT" && "$ENGINE_PYTHON" -m scripts.train_semantic "${args[@]}" )
}

# [1] 导出快照
log "[1] 导出数据快照 (config=$CONFIG_PATH)"
( cd "$BACKEND_DIR" && CONFIG_PATH="$CONFIG_PATH" go run ./cmd/export_snapshot )

case "$SNAPSHOT_DIR" in
  /*) SNAPSHOT_ROOT="$SNAPSHOT_DIR" ;;
  *)  SNAPSHOT_ROOT="$BACKEND_DIR/$SNAPSHOT_DIR" ;;
esac
run_id="$(ls -1t "$SNAPSHOT_ROOT" | head -1)"
[ -n "$run_id" ] || die "未在 $SNAPSHOT_ROOT 下找到快照目录"
log "快照 ID: $run_id"

# [2] 快照交给 engine，并按契约校验
log "[2] 拷贝快照到 engine (run_id=$run_id)"
mkdir -p "$ENGINE_ROOT/dataset/platform_snapshot"
SNAPSHOT_DEST="$ENGINE_ROOT/dataset/platform_snapshot/$run_id"
rm -rf "$SNAPSHOT_DEST"
cp -r "$SNAPSHOT_ROOT/$run_id" "$SNAPSHOT_DEST"
"$ENGINE_PYTHON" "$ENGINE_ROOT/contracts/v1/validate.py" snapshot "$SNAPSHOT_DEST" \
  || die "快照不符合 contracts/v1，停止交接"

# [3] 训练（--infer-only 跳过；灰度/回滚时确保回退模型可用）
if [ "$INFER_ONLY" -eq 0 ]; then
  log "[3] 训练模型 ($TOWER_KIND)"
  train_model "$TOWER_KIND"
  if [ "$ROLLOUT_ENABLED" -eq 1 ]; then
    if [ ! -f "$FALLBACK_MODEL_DIR/semantic_recall.pt" ]; then
      log "[3b] 训练灰度回退模型 ($FALLBACK_TOWER_KIND)"
      train_model "$FALLBACK_TOWER_KIND"
    else
      log "[3b] 复用已有回退模型 $FALLBACK_MODEL_DIR/semantic_recall.pt"
    fi
  fi
else
  # 兼容旧版单槽位 model/semantic_recall.pt：类型匹配时迁移到按模型类型分目录，
  # 让升级后能立即 --infer-only / --rollback 到已有确定性模型。
  if [ ! -f "$MODEL_DIR/semantic_recall.pt" ] && [ -f "$MODEL_ROOT/semantic_recall.pt" ]; then
    legacy_kind="$("$ENGINE_PYTHON" -c 'import sys,torch; c=torch.load(sys.argv[1], map_location="cpu"); print(c.get("tower_kind", "deterministic"))' "$MODEL_ROOT/semantic_recall.pt" 2>/dev/null || echo unknown)"
    if [ "$legacy_kind" = "$TOWER_KIND" ]; then
      log "[3] 迁移旧单槽位模型 → $MODEL_DIR"
      mkdir -p "$MODEL_DIR"
      cp "$MODEL_ROOT/semantic_recall.pt" "$MODEL_DIR/semantic_recall.pt"
      if [ -f "$MODEL_ROOT/metrics_semantic.json" ]; then
        cp "$MODEL_ROOT/metrics_semantic.json" "$MODEL_DIR/metrics_semantic.json"
      fi
    fi
  fi
  [ -f "$MODEL_DIR/semantic_recall.pt" ] \
    || die "模型不存在: $MODEL_DIR/semantic_recall.pt（请先完整训练一次，或去掉 --infer-only）"
  if [ "$ROLLOUT_ENABLED" -eq 1 ]; then
    [ -f "$FALLBACK_MODEL_DIR/semantic_recall.pt" ] \
      || die "回退模型不存在: $FALLBACK_MODEL_DIR/semantic_recall.pt（灰度/回滚前需先完整训练回退模型）"
  fi
  log "[3] 跳过训练（--infer-only / --rollback，复用 $MODEL_DIR/semantic_recall.pt）"
fi

# [4] 全量推理（含可选的用户级灰度/回滚）
log "[4] 全量推理"
infer_args=(--data-source platform
            --snapshot-dir "dataset/platform_snapshot/$run_id"
            --model-dir "$MODEL_DIR"
            --out-dir "$MODEL_ROOT")
if [ "$ROLLOUT_ENABLED" -eq 1 ]; then
  infer_args+=(--rollout-percent "$MULTI_INTEREST_ROLLOUT_PERCENT"
               --rollout-seed "$MULTI_INTEREST_ROLLOUT_SEED"
               --fallback-model-dir "$FALLBACK_MODEL_DIR")
fi
( cd "$ENGINE_ROOT" && "$ENGINE_PYTHON" -m scripts.run_batch_infer "${infer_args[@]}" )

# [4.5] 产物按契约校验（校验器是 engine 仓库的一部分）
log "[4.5] 校验推荐产物"
REC_FILE="$MODEL_ROOT/recommendations.json"
ENV_FILE="$MODEL_ROOT/recommendations.meta.json"
SUMMARY_FILE="$MODEL_ROOT/run_summary.json"
"$ENGINE_PYTHON" "$ENGINE_ROOT/contracts/v1/validate.py" recommendations \
  "$REC_FILE" --envelope "$ENV_FILE" \
  || die "推荐产物不符合 contracts/v1，停止交接"

# [5] 推理结果放回 platform
log "[5] 回传推荐结果 (data/recommendations.json)"
mkdir -p "$BACKEND_DIR/data"
cp "$REC_FILE" "$BACKEND_DIR/data/recommendations.json"
# 旁挂信封（可选，缺失不影响）：生成的元信息/分数/理由，供结果追溯与推荐解释使用
if [ -f "$ENV_FILE" ]; then
  cp "$ENV_FILE" "$BACKEND_DIR/data/recommendations.meta.json"
fi
# 运行摘要（可度量/可运维）：模型分流、解释覆盖率、兴趣诊断、离线指标摘要
if [ -f "$SUMMARY_FILE" ]; then
  cp "$SUMMARY_FILE" "$BACKEND_DIR/data/run_summary.json"
fi

# [6] 管理员登录并导入缓存表
log "[6] 导入推荐缓存"
login_resp="$(curl -sf -X POST "$BASE_URL/api/v1/auth/login" \
  -H 'Content-Type: application/json' \
  -d "{\"username\":\"$ADMIN_USER\",\"password\":\"$ADMIN_PASS\"}")" \
  || die "登录失败——请确认后端已启动 ($BASE_URL) 且管理员账号正确"

token="$(printf '%s' "$login_resp" | "$ENGINE_PYTHON" -c \
  'import sys,json; print(json.load(sys.stdin)["data"]["access_token"])')"
curl -sf -X POST "$BASE_URL/api/v1/admin/recommendations/import" \
  -H "Authorization: Bearer $token" \
  -H 'Content-Type: application/json'
printf '\n'

log "完成，推荐已更新（tower_kind=$TOWER_KIND，产物目录=$MODEL_ROOT）"
