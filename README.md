# 关机也能抢：Northflank 常驻容器（当前主力）+ GitHub Actions 备份

> **当前状态（2026-12-27）**：抢机主力已迁到 **Northflank 常驻容器**（`Dockerfile` +
> `grab-loop.sh`），GitHub workflow 已 **disable**（可逆）。
> 迁移原因与实测数据见下面第 8 节。部署清单见仓库根的 `northflank-setup.txt`
> （该文件被 .gitignore 忽略，只存在本机）。
>
> 为什么不再推荐"多通道同时跑"：实测两条 120s 通道并发会让 Oracle 按
> user/tenant 限流，把其中一条通道的整轮尝试全变成
> `TooManyRequests`（见第 6 节 #45/#46 对照数据）。**单通道 24/7 才是正解。**

原理：`grab-loop.sh` 在容器里每轮先实时查一次 tenancy 里的 A1 实例，没有就调用
`oci-arm-catcher.sh` 持续轮询 `LaunchInstance`；抢到后自动扩引导卷、改 VPUs、
推 Server酱 微信，然后停止轮询（**绝不会再抢第二台**）。

原来的 GitHub 路线：免费 runner 按 cron（`*/15`）跑 workflow，每次 job 内部连续
重试约 13 分钟。你的电脑关不关机都不影响。

> ⚠️ GitHub 的 cron **不保证精确**，实测 `*/15` 的真实间隔是 2~5 小时，
> 所以它只适合当备份通道，不适合当主力。

## 1. 全自动（推荐）：一条命令建私有仓库 + push + 配 Secrets/Variables

在上层工作区目录跑（脚本会直接读你本机 `~/.oci/config`、`oci-arm-catcher\.env`
和 `~/.ssh/id_ed25519.pub`，不用手抄任何东西）：

```powershell
cd f:\projects\VS_code\Oracle
.\setup-grab-repo.ps1 -DryRun     # 先看要上传哪些值（私钥只显示字节数）
.\setup-grab-repo.ps1             # 交互粘贴 PAT，自动建库/推送/上传/触发首轮
```

需要的 PAT（Personal Access Token）：
- **Fine-grained**（推荐）：Expiration 自己定；Resource owner 选你自己的账号；
  Repository permissions 至少 `Contents: Read and write`、`Actions: Read and write`、
  `Administration: Read and write`；Repository access 选 `All repositories`
  （因为要新建仓库）。
- **Classic**：勾选 `repo` + `workflow` 两个 scope 即可。

> ⚠ **实测坑（2026-10-21）**：fine-grained token 即使把 Actions 设成 Read and write，
> `git push` 里包含 `.github/workflows/*` 时仍可能被 pre-receive hook 拦下：
> `refusing to allow a Personal Access Token to create or update workflow ... without 'workflow' scope`
> 三种解法，任选：
> 1. 换 **Classic token**（勾 `repo` + `workflow`）→ 直接 `.\setup-grab-repo.ps1`，一次到位；
> 2. `.\setup-grab-repo.ps1 -ApiPush` → 其它文件用 Contents API 上传，workflow 文件你在
>    网页 Add file → Create new file 手动粘贴（网页提交不受 token scope 限制）；
> 3. 在网页上把整个仓库手建（含 workflow 文件），然后 `.\setup-grab-repo.ps1 -SkipPush`
>    只上传 Secrets/Variables 并触发运行。
> 另外：给已存在的 token 改权限，GitHub 不一定让旧 token 长出新能力，必要时重新生成一个。

> Token 只出现在命令行（通过 `http.extraheader` 传给 git），**不会**写进
> `.git/config`；Secrets 用 libsodium `crypto_box_seal` 加密后才上传。
> 想省交互可以把 token 先放文件：`.\setup-grab-repo.ps1 -TokenFile $env:TEMP\gh.txt`
> （用完记得删掉那个文件）。

脚本跑完会打印仓库/Actions 页面链接，并自动 `workflow_dispatch` 触发一次验证。
核对页面：`https://github.com/<你>/<仓库名>/settings/secrets/actions`

> **本次实际产出的仓库是 `Tranqmanor/oci-arm-grab`（公开）**，用命令：
> `.\setup-grab-repo.ps1 -Repo oci-arm-grab -Public -VarsToSecrets -DeleteVars`
> 本地目录名 `oci-grab-cloud\` 只是脚本的「载荷目录」，与线上仓库名无关。

## 1.5 公开仓库模式（推荐：不占 Actions 分钟数）

私有仓库的 GitHub-hosted runner 每月只有 2,000 分钟，`*/15` + 每轮 ~11 分钟
两天就会烧光；**公开仓库的 Linux runner 不计分钟数**，可以真正全天候轮询。

```powershell
cd f:\projects\VS_code\Oracle
.\setup-grab-repo.ps1 -Repo oci-arm-grab -Public -VarsToSecrets -DeleteVars
```
这条会：把仓库改成 public → 把 11 个 Variables 的值写进 Secrets → 删掉 Variables
→ push → 触发一轮。workflow 里取的是 `${{ vars.X || secrets.X }}`，所以两种放法都兼容。

> 刚建仓就改可见性，GitHub 常返回
> `422 Failed to update visibility. A previous repository operation is still in progress.`
> 脚本已内置退避重试（最多约 100 秒）；仍失败就等十几秒重跑
> `.\setup-grab-repo.ps1 -Repo oci-arm-grab -Public -VarsToSecrets`，
> 或在网页 Settings → Danger Zone → Change visibility 手动改公开。
> 这一步失败**不会**中断后面的 push / Secrets 上传。

公开前必须确认的两件事：
1. **仓库文件里不要写死 OCID**（本仓库的 README 已改成占位符；如果你自己加过
   真实 OCID，记得清掉 —— git 历史里也留着，必要时重建仓库）；
2. API 私钥只存在于 Secrets 里。公开仓库对 fork 的 PR 默认**不会**暴露 Secrets，
   但请别在仓库里放任何 `.pem`（`.gitignore` 已经拦了）。

> 用完之后想再关回去：`Settings → Danger Zone → Change visibility`。

## 2. 手动路线（不想用脚本时）

建一个**私有**仓库（不要把仓库公开，OCIDs 虽不算秘密但没必要公开）：

```powershell
cd f:\projects\VS_code\Oracle\oci-grab-cloud
git init
git add .
git commit -m "oci arm grabber on GH Actions"
# 在 GitHub 上建 private repo 后：
git branch -M main
git remote add origin https://github.com/<你的用户名>/oci-grab-cloud.git
git push -u origin main
```

> cron 只在**默认分支**上生效；仓库如果 60 天没活动，GitHub 会自动停用定时任务
> （Settings → Actions 里可以重新打开）。

## 3. 配置 Secrets（Settings → Secrets and variables → Actions → New repository secret）

> 用 `setup-grab-repo.ps1` 的话这一节和第 4 节会自动完成，下面只作为核对清单。

| Secret | 内容 | 从哪拿 |
|---|---|---|
| `OCI_TENANCY_OCID` | `ocid1.tenancy.oc1..aaaa...` | 控制台 Profile → Tenancy → Tenancy OCID |
| `OCI_USER_OCID` | `ocid1.user.oc1..aaaa...` | 控制台 Profile → My Profile → OCI 用户 OCID |
| `OCI_KEY_FINGERPRINT` | 形如 `xx:xx:xx:...` | 本机 `Select-String fingerprint $HOME\.oci\config`（和上传到控制台的那把公钥配对） |
| `OCI_API_KEY_PEM` | **私钥全文**（`-----BEGIN PRIVATE KEY-----` 到 `-----END...`） | 本机 `~/.oci/config` 里 `key_file=` 指向的那个 `.pem` 文件 |
| `ARM_SSH_PUB_KEY` | 要注入实例的 **公钥** 一行 | 本机 `Get-Content $HOME\.ssh\id_ed25519.pub` |
| `SERVERCHAN_KEY`（可选） | Server酱 的 SendKey | https://sct.ftqq.com/ ，抢到后推微信 |

## 4. 配置 Variables（同一页面 → Actions variables → New repository variable）

> ⚠ **仓库如果是公开的，别把 OCID 放在 Variables 里**（Variables 在仓库设置和 Actions
> 日志里可见）。公开仓库请一律放 Secrets：
> `..\setup-grab-repo.ps1 -Public -VarsToSecrets -DeleteVars`
> 会把下面这些值搬进 Secrets 并删掉 Variables。workflow 里取的是
> `${{ vars.X || secrets.X }}`，两种放法都能读到，不用改代码。

| Variable | Value（换成你自己的） |
|---|---|
| `OCI_REGION` | home region，如 `ap-singapore-1` |
| `COMPARTMENT_ID` | `ocid1.tenancy.oc1..` 你的 tenancy OCID |
| `AVAILABILITY_DOMAIN` | 如 `XXXX:AP-SINGAPORE-1-AD-1` |
| `SUBNET_ID` | `ocid1.subnet.oc1.<region>....`（能分公网 IP 的子网） |
| `IMAGE_ID` | `ocid1.image.oc1.<region>....`（**aarch64/ARM** 镜像） |
| `OCPUS` | `2` |
| `MEMORY_GB` | `12` |
| `DISPLAY_NAME` | `arm-free-1` |
| `BOOT_VOLUME_SIZE_GB` | `150` |
| `BOOT_VOLUME_VPUS_PER_GB` | `10`（Balanced；>10 是付费档） |
| `RETRY_INTERVAL` | `120`（别设 60，容易撞 429 TooManyRequests） |

变量名可以从本机一键导出对照（不打印私钥）：

```powershell
cd f:\projects\VS_code\Oracle
Get-Content .\oci-arm-catcher\.env -Encoding UTF8 | Select-String -Pattern '^(COMPARTMENT_ID|AVAILABILITY_DOMAIN|SUBNET_ID|IMAGE_ID|OCPUS|MEMORY_GB|DISPLAY_NAME|BOOT_VOLUME|RETRY_INTERVAL)='
Select-String -Path $HOME\.oci\config -Pattern 'region|tenancy|user|fingerprint'
```

## 5. 先手动跑一次验证

Actions → *oci-arm-grab* → **Run workflow**。看日志：

- `写 ~/.oci/config 和公钥` 步骤应打出可用域 JSON（证明认证 OK）；
- `抢 ARM` 步骤出现 `InternalError: Out of host capacity.` = 一切正常，只是还没容量；
- 真的抢到时 job 会成功结束，并自动把引导卷扩到 150 GB、设成 10 VPUs/GB，
  再推一条 Server酱 微信通知。

## 6. 注意事项 / 限制

- **认证私钥放 GitHub Secrets**：等于把钥匙交给 GitHub（公开仓库也一样，fork 的 PR
  默认拿不到 Secrets）。抢完可以把这个 API key 在控制台 API keys 里 **删除/换新**（一分钟的事），
  或者用一条只授予 `use-compute-instance` 相关权限的独立 IAM 用户来生成 key。
- cron 实际触发可能延迟几分钟到**几小时**（GitHub 调度器高峰期会合并/延迟 schedule，
  官方不保证精确性）。本仓库实测 `*/15` 的真实间隔在 **2~5 小时**，
  所以**不能只依赖 GitHub 一条通道**——务必让本机 `.\arm.ps1 grab-bg` 也一起跑。
- 想更密：把 `cron` 改成 `'*/5 * * * *'`（5 分钟一轮），job 内部连续跑 13 分钟，
  并发组 `arm-grab` 会防止重叠。**注意**：调密 cron 并不能让 GitHub 更快触发，
  真正的提升来自本地轮询 + 拉长单轮窗口。
- **单轮窗口**：`timeout 780s` ÷ `RETRY_INTERVAL 120s` ≈ 每轮 6~7 次 launch 尝试
  （`timeout-minutes: 20` 留够了扩卷/通知的余量）。
- **分钟数**：私有仓库每月 2000 分钟，15 分钟一轮 ≈ 每月 ~1000 分钟，够用但占一半；
  **公开仓库的 GitHub-hosted Linux runner 不计分钟数**（本仓库当前就是公开模式），
  所以拉长 `timeout` 不增加费用。想省：把单次 `timeout 780s` 调小（比如 240s）。
- GitHub runner 出口 IP 是微软 Azure 段的（美国），API 调用没问题；真正建实例也是
  在你自己 tenancy 里，不受影响。
- **本机也在跑同一条轮询**（`.\arm.ps1 grab-bg`）时，两个轮询器会一起打
  `LaunchInstance` 并撞 `TooManyRequests`。**不是「偶尔、不影响」**——实测有过一整轮
  7 次尝试全被限流废掉（见下面 #45/#46 对照数据）。429 属于 retryable，轮询不会断，
  但被限的那条通道当轮等于白跑。
- **自检小坑**：`$GITHUB_PATH` 只对后续步骤生效，当前步骤里 `oci` 不在 PATH，
  必须用绝对路径 `"$HOME/oci-venv/bin/oci"`；`bash -e` 下 `timeout` 返回 143
  会被当成失败，脚本里已用 `set +e` + 自己判退出码解决。
- **两条通道并发时会被 Oracle 限流（已知行为，不是 bug）**。两个轮询器同时打
  `LaunchInstance` 会触发 `TooManyRequests: Too many requests for the user`，
  实测代价是其中一条通道的尝试整段作废：

  | 轮次 | 配置 | GitHub 有效探测 | 本地有效探测 |
  |---|---|---|---|
  | #45 | 无错峰偏移 | **0/7 全被 429** | 6/6 正常 |
  | #46 | 随机偏移 31s | **7/7 正常** | 1/6（5 次 429） |

  429 与两通道请求落在同一分钟内严格相关，#33 恢复正常、#34 又撞，说明这靠相位
  避不干净。现在保留错峰、两条都维持 120s，**约一半尝试被 429 吃掉是预期内的**，
  抢到实例靠的是总尝试次数够多，不是单次成功率。429 在脚本里属于 retryable，
  会照常等 `RETRY_INTERVAL` 再打，不会中断轮询。
  想彻底消除竞争只能降频或只留一条通道（见上一条 2026-10-28 的权衡记录）。
- **抢机脚本已内联进本仓库**（`oci-arm-catcher.sh`，别再改成临时 clone 上游）。
  2026-10-28 踩过坑：上游 `alexpua/oci-arm-catcher` 改名为 `deeplabua/oci-arm-catcher`
  并用 Rust 重写，根目录的 `oci-arm-catcher.sh` 被挪进 `legacy/`，于是 clone 后
  `chmod +x oci-arm-catcher.sh` 直接 `No such file or directory`，整轮 job 变红。
  内联版本来自上游 `legacy/oci-arm-catcher.sh`（blob sha `3df6956`，14223 字节，LF），
  退出码语义不变（0=抢到 / 124·143=超时继续等 / 其它=真错误），必填键集合不变，
  所以 `.env` 无需改动。仓库里的 `.gitattributes` 强制 `*.sh` 以 LF 入库——
  Windows 上 `core.autocrlf` 会把 `.sh` 转成 CRLF，那样 bash 会因行尾 `\r` 报错。

## 7. 不想用 GitHub 的另外两条路

1. **另一台常开的机器**（家里的 NAS / 树莓派 / 安卓 Termux / 别人的 VPS）跑 Bash 版：
   ```bash
   # 方式一（推荐）：用本仓库内联好的脚本，不受上游目录变动影响
   git clone https://github.com/Tranqmanor/oci-arm-grab.git && cd oci-arm-grab
   pip install oci-cli && oci setup config
   vi .env                            # 键值照抄本机 oci-arm-catcher\.env（脚本读同目录 .env）
   nohup ./oci-arm-catcher.sh > catcher.log 2>&1 &

   # 方式二：上游原版。注意 2026-10-27 起仓库改名 deeplabua/、bash 版挪进 legacy/，
   # 且 .env 必须和脚本放同一目录（不是仓库根目录）
   git clone https://github.com/deeplabua/oci-arm-catcher.git && cd oci-arm-catcher
   cp .env.example legacy/.env && vi legacy/.env
   nohup ./legacy/oci-arm-catcher.sh > catcher.log 2>&1 &
   ```
   这条是 24/7 秒级轮询，比 cron 更密，且不依赖第三方。
2. **先建一台免费的 AMD 小机器**（`VM.Standard.E2.1.Micro`，ARM 额度之外的另一份免费
   额度），在上面挂抢机脚本。控制台直接创建，如果也提示 out of capacity，就把这台
   小机器的创建也交给上面这个 workflow（把 `--shape` 换成 micro 即可）。

## 8. Northflank 常驻容器（当前主力通道）

### 为什么迁过去

| 通道 | 问题 |
|---|---|
| 本机 `grab-bg` | **从睡眠恢复不算登录**，`Startup`/`HKCU Run` 不会重新触发；实测 2026-12-06 保活进程被硬杀后本地通道停摆 4.5 小时 |
| GitHub Actions | cron 实测 2~5 小时才一轮，每轮只有 ~13 分钟窗口 |
| 两条同时跑 | Oracle 按 user/tenant 限流，整轮尝试变 `TooManyRequests`（第 6 节数据） |

Northflank 免费 Sandbox 给的是 **always-on、不休眠** 的常驻容器，正好补上这个洞。

### 部署步骤

1. 注册 https://app.northflank.com/signup —— **必须绑卡**（官方要求，只验证不扣款）
2. 新建 project，region 随意（抢的是 Oracle 的容量，与出口 IP 无关）
3. 建 **Service**（不是 Job），Source 选 Git repo `Tranqmanor/oci-arm-grab`，
   用仓库根目录的 `Dockerfile` 构建
4. 变量按 `northflank-setup.txt`（本机文件，含全部真实值）逐项填进去，
   全部建成 **Secret / Locked** 类型，尤其 `OCI_API_KEY_PEM`
5. **不填 port、不建 domain**（纯出站轮询），实例数 1
6. 算力选 `nf-compute-50`（0.5 vCPU / 1GB ≈ $6/月，在 $20/月免费额度内）；
   想更省用 `nf-compute-20`（0.2 vCPU / 512MiB ≈ $2.4/月）
7. 部署后看容器日志，应出现：
   ```
   [..] 抢机容器启动：AD=yxBB:AP-SINGAPORE-1-AD-1 shape=2OCPU/12GB interval=120s
   [..] 开始一轮轮询
   === oci-arm-catcher started ... ===
   [..] Attempt #1
     -> InternalError: Out of host capacity.
   ```

### grab-loop.sh 干了什么（为什么不能裸跑 oci-arm-catcher.sh）

上游 bash 版脚本**没有**「已有 A1 实例就停」的前置检查（PowerShell 版有
`STOP_IF_A1_EXISTS`，bash 版没有）。容器随时可能被重启或回收，裸跑的后果是
**再抢第二台** —— 两台 150GB 引导卷会超出 Always Free 的 200GB 块存储额度，
可能开始计费。所以 `grab-loop.sh` 每轮先做：

1. `oci compute instance list` 实时查 A1（过滤 `VM.Standard.A1*` 且非 `TERMINATED`）
   → **有实例就收尾并停止轮询，绝不建第二台**。每轮从 API 实查，不存本地状态，
   所以容器重启后依然幂等
2. 没有 → 跑 `oci-arm-catcher.sh`
3. 抢到（rc=0）→ 扩引导卷到 `BOOT_VOLUME_SIZE_GB`、设 `BOOT_VOLUME_VPUS_PER_GB`、
   推 Server酱 → 进入停手状态
4. rc≠0 → 通知限流（每 5 轮一次，避免刷屏）→ 120 秒后自动重来

缺必填变量时会**直接列出缺哪几个并退出**，不会跑到一半才失败。

### 本地冒烟测试（已做，Docker 29.6.1）

```powershell
cd oci-grab-cloud
# 国内网络建议换源，否则 38MB 的 oci 包在 ~38kB/s 下要等十几分钟
docker build --build-arg PIP_INDEX_URL=https://pypi.tuna.tsinghua.edu.cn/simple -t oci-nf-test .
docker run --rm --entrypoint oci oci-nf-test --version   # 3.99.1
docker run --rm oci-nf-test                              # 应打印缺失变量清单并退出 1
```

### 通知配置（抢到要第一时间知道）

`grab-loop.sh` 的 `notify()` 会把消息**同时扇出**到所有已配置的通道，各通道独立容错——
某个通道挂了只记日志，绝不影响抢机主流程。

| 通道 | 需要设的变量 | 怎么拿 |
|---|---|---|
| **微信**（推荐，零成本） | `SERVERCHAN_KEY` | 去 https://sct.ftqq.com 用微信扫码登录，页面上就是你的 SendKey（形如 `SCTxxxxTxxxx`）。官方口径：**永久免费，每天 5 条**（新用户送 7 天 1000 条/天试用）。原理就是一个 HTTP 请求：`POST https://sctapi.ftqq.com/<SendKey>.send`，参数 `title` + `desp` |
| **企业微信 / 钉钉群机器人** | `WECOM_WEBHOOK` | 在群里「群机器人 → 添加」得到的 webhook URL。两者 payload 兼容（`msgtype=text`） |
| **Telegram** | `TELEGRAM_BOT_TOKEN` + `TELEGRAM_CHAT_ID` | @BotFather 建 bot 取 token；chat_id 调 `getUpdates` 取。**注意国内手机需要代理才能收到消息** |
| **邮件** | `SMTP_HOST` / `SMTP_PORT` / `SMTP_USER` / `SMTP_PASS` / `MAIL_FROM` / `MAIL_TO` | 见下面两条坑 |

邮件的两个坑（不踩会一直发不出去）：

1. **别用 25 端口**。云厂商默认封出站 25（Northflank 底层是 AWS/GCP），症状是连接超时。
   用 **465（隐式 SSL，脚本默认）** 或 **587（STARTTLS）**，脚本按端口自动选。
2. **QQ / 163 邮箱不能填登录密码**，要在邮箱设置里开启 POP3/SMTP 服务并生成**授权码**，
   把授权码填进 `SMTP_PASS`：
   - QQ：`SMTP_HOST=smtp.qq.com`、`SMTP_PORT=465`、`MAIL_FROM` 填完整邮箱
   - 163：`SMTP_HOST=smtp.163.com`、`SMTP_PORT=465`
   - Gmail：`SMTP_HOST=smtp.gmail.com`、`SMTP_PORT=465`，需 App Password

脚本还会**校验响应体**：Server酱 / 企业微信即使 key 无效或当日超额，也照样返回
HTTP 200，错误码藏在 body 里。不校验就会出现"日志说已发送、你一条都没收到"。
（实测无效企微 webhook 返回的就是 `200 + {"errcode":93000...}`，已被正确判为失败。）

容器启动时会打印识别到的通道，方便确认没配漏：

```
[..] 通知通道: serverchan微信 邮件
```

若显示 `无（只写容器日志，建议至少配一个）`，那抢到时只能主动去看 Northflank 日志。

**不用等抢到就能验证通知**——在 Northflank 容器 Console 里执行：

```bash
log() { echo "[$(date +%H:%M:%S)] $*"; }
eval "$(awk '/^notify\(\) \{/,/^\}/' /app/grab-loop.sh)"
notify "这是一条测试消息" "Northflank 通知测试"
```

会逐通道打印 `成功=[...] 失败=[...]`。

另外：**默认只在抢成功时推送**，异常退出（认证/参数类致命错误）只写容器日志、不发通知，
免得日常噪音把 Server酱 的每日 5 条额度耗掉、真抢到时反而收不到。
想连异常也推送，加变量 `NOTIFY_FATAL=true`（仍只在第一次推，之后退避 10 分钟）。

**本项目实际采用的配置**（2026-12-27）：

- ✅ `SERVERCHAN_KEY` —— 已用真实 key 从容器里发过一条，服务端返回 `code:0`、微信实收，链路确认通
- ❌ 邮件 —— 暂不配置。原因：`tranqmanor@outlook.com` 只能收不能发，微软已在所有租户关闭
  Basic Auth 并禁用 app password，SMTP 发信需 OAuth2（注册 Entra 应用），成本远超收益。
  真要加邮件兜底，用 QQ/163 邮箱当发件方，或让 `notify()` 改走 HTTPS 邮件 API（Brevo 等）
- `NOTIFY_FATAL` 保持默认 `false`：**只有抢成功才推送**

⚠️ 变量加完必须 **Redeploy**，容器才会重新构建并拿到新变量；启动日志里的
`通知通道:` 一行就是最直接的确认依据。

### 安全提醒

- API 私钥现在存在第三方云。抢到之后建议去 OCI 控制台 **Profile → API keys**
  删掉或更换这把 key
- 更稳妥：为抢机单独建一个只授予 compute 相关权限的 IAM 用户来生成 key
- 免费档官方标注 "should not be used for production applications"，容器可能被回收；
  因为有每轮实时 A1 检查，回收/重启都是安全的

### 想切回 GitHub 备份（可逆）

```powershell
# 重新启用 workflow（workflow id = 391585841）
Invoke-RestMethod -Method Put -Uri 'https://api.github.com/repos/Tranqmanor/oci-arm-grab/actions/workflows/391585841/enable' `
  -Headers @{Authorization="Bearer <PAT>"; 'X-GitHub-Api-Version'='2022-11-28'}
```
注意：启用后**别和本机 grab-bg 同时高频跑**，否则又会撞限流。

