# fc-e2e — fcounter 全链路验收

基于 [gt-auto](https://github.com/xinchentechnote/gt-auto) 的跨仓端到端测试仓：
以**真实 Go SDK 绑定**（cgo → [fbsdk](https://github.com/xinchentechnote/fbsdk) 的
`fbsdk-ffi` cdylib）驱动 [fcounter](https://github.com/xinchentechnote/fcounter)，
对沪深两市场主链路做消息级黑盒验收。

被测系统（fbsdk / fcounter）与测试工具（gt-auto）各自独立演进，发布验收标准
（用例权威副本 + 编排脚本）收拢在本仓——验收不随任一被测仓的构建/CI 布局变化。

## 覆盖

沪（SSE Binary）与深（SZSE Binary）同构各一轮，每轮两用例：

| 用例 | 步骤 |
|---|---|
| 下单全链路 | SDK 发单 → 交易所收单逐字段校验 → 交易所回受理确认 + 成交回报 → SDK 逐字段校验 |
| 撤单拒绝 | SDK 撤未知订单 → SDK 收撤单拒绝（0x0020） |

隐含契约：受理确认先行、回报序号连续分配、OrdType/ClOrdID 双市场映射。

**标的与账号对齐 [fin-test-dataset](https://github.com/xinchentechnote/fin-test-dataset)**
（`stock/` v0.2.0）：

| e2e 数据 | 数据集 ID | 值 | 说明 |
|---|---|---|---|
| 沪市标的 | STK001 | 600000 浦发银行 | 测试价格 10.15（对齐 STK001 avg_cost） |
| 深市标的 | STK005 | 300750 宁德时代 | 测试价格 205.60（对齐 STK005 avg_cost；选数字无前导零的样本规避回环歧义） |
| 沪市账号 | ACC001 | 1000 万 CNY | 单市场沪进程 initial_cash 对齐其 total_balance |
| 深市账号 | ACC002 | 500 万 CNY | 深进程/dual 绑定 `2:2:ACC002`，资金对齐其 total_balance |
| 双市场 | ACC001 + ACC002 | 1500 万 CNY | 单账本跨市场 = 两账户合计 |

会员/席位维度（PBU、BranchID、ClearingFirm、SetID）数据集未定义，保持既有测试值。

验收分三阶段（`scripts/e2e_gt_auto.sh` 一次跑完）：

1. **单市场回归**：沪 / 深各起一个 counter-app 进程（嵌套节单节配置），各跑本市场
   两个用例——单市场部署形态的回归保障；
2. **双市场**：单 counter-app 进程 + 两根网关线程同时接 SSE/SZSE 模拟器，沪深用例
   合并为 `fcounter_dual_test_case.csv` 单轮交错执行（`fcounter_dual_szse_68/67`
   为合并执行顺序下的 SeqNum/ExecID 期望）——验收单进程双市场（账本统一、按市场
   路由）。注意不做「两轮编排」：tgw 监听重启会让柜台网关断线，in-flight 申报
   丢失是 README 明示的未实现缺口，验收不依赖它。

每个阶段结束后对柜台发 SIGTERM，并**断言进程在 10s 内退出且走到「M4 运行总结」**——
停机挂死会使验收失败，不再用超时强杀兜底（单市场配置的停机挂死回归正是被旧的
「TERM → 2s → KILL」掩盖的）。

## 布局

| 路径 | 内容 |
|---|---|
| `e2e/gtauto/` | 验收用例权威副本：CSV 用例 + 模拟器编排 TOML（沪/深各一套，2026-10 自 fcounter 仓迁入） |
| `scripts/e2e_gt_auto.sh` | 全链路编排：构建三仓 → 起柜台 → 沪/深各跑一轮 → 确定性停机 |

## 拓扑（每市场一轮）

```text
gt-auto fbsdk 模拟器(真实 Go SDK, cgo) ──▶ fcounter ingress
fcounter counter-gw-sse/szse ──────────▶ gt-auto 交易所侧（会话自动应答）
```

gt-auto 交易所侧对网关 Logon 自动回 PlatformState Open（counter-gw 登录就绪约定），
会话帧不占用例队列；用例只编排业务报文（发单/收单/受理/成交/撤拒）。

## 运行

前置：本仓与 `../fcounter`、`../fbsdk` 同级检出（`FCOUNTER_DIR` / `FBSDK_DIR` 可覆盖）；
Rust + Go 1.25+ 工具链；私有仓 git 凭证（fcounter 构建经 git tag 拉取 fcp / fbsdk）。

gt-auto 二进制来源三选一，脚本自动择一（优先级从高到低）：

1. `GT_AUTO_BIN` 显式指定的预编译二进制；
2. `GT_AUTO_DIR` 检出现场构建（默认 `../gt-auto`，CI 走这条路）；
3. PATH 中的 `gt-auto-fcounter`——本地推荐：安装一次，日常无需 gt-auto 检出。

```sh
# 方式一：本地安装（gt-auto 检出在别处时以 GT_AUTO_DIR 指定）
GT_AUTO_DIR=$HOME/workspace/gt-auto ./scripts/install_gt_auto.sh   # → ~/go/bin/gt-auto-fcounter
./scripts/e2e_gt_auto.sh

# 方式二：gt-auto 同级检出现场构建
./scripts/e2e_gt_auto.sh

E2E_KEEP=1 ./scripts/e2e_gt_auto.sh   # 保留 /tmp/fcounter-gtauto.*（柜台日志 + JSON 报告）
```

安装的二进制动态链接 fbsdk-ffi cdylib 并记录其路径——fbsdk 检出移动后须重跑安装。

## 与 gt-auto 仓 testdata 的关系

[gt-auto `pkg/testcase/testdata/`](https://github.com/xinchentechnote/gt-auto/tree/main/pkg/testcase/testdata)
保留同一套 `fcounter_*` 用例作为**工具自测副本**（无 cgo / 无网络下覆盖用例解析、
配置构造、报文分发）。counter 契约（字段映射/回报语义/拒绝码）变更时：
先改本仓权威副本并对真柜台验证通过，再同步 gt-auto 侧副本。

## CI

[.github/workflows/e2e.yml](.github/workflows/e2e.yml) 将 fcounter / fbsdk / gt-auto
按同级布局检出后执行同一脚本。四仓均为私有仓库：checkout 与 cargo git 依赖都走
secret `XC_READ_TOKEN`（对各仓只读的 fine-grained PAT；cargo 侧依赖 fcounter
`.cargo/config.toml` 的 `git-fetch-with-cli`，缺一即 404）。失败时上传
`/tmp/fcounter-gtauto.*` 下的柜台日志与报告。

## License

MIT，见 [LICENSE](LICENSE)。
