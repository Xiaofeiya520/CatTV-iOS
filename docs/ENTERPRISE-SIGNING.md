# CatTV 企业签名下载

别人不用签名工具，点链接就能装。证书和密码只填进 GitHub Secrets，不进代码、不发聊天。

## 一次性准备（仓库主人操作）

### 1. 填 3 个 Secret

打开仓库 **Xiaofeiya520/CatTV-iOS → Settings → Secrets and variables → Actions → New repository secret**，逐个添加：

| Secret 名称 | 填什么 |
|---|---|
| `ENTERPRISE_CERT_P12_BASE64` | 企业证书 `.p12` 文件的 base64 |
| `ENTERPRISE_CERT_PASSWORD` | `.p12` 的密码 |
| `ENTERPRISE_PROVISION_BASE64` | 企业描述文件 `.mobileprovision` 的 base64 |

在 Mac 终端把文件转成 base64 并复制到剪贴板，然后粘贴到 Secret 的 Value 里：

```bash
base64 -i 你的证书.p12 | pbcopy
base64 -i 你的描述文件.mobileprovision | pbcopy
```

要求：描述文件是企业（In-House）类型，App ID 是 `app.cattv.ios` 或通配符 `*`。不匹配时打包会直接报错说明原因。

### 2. 开 GitHub Pages（下载页）

仓库 **Settings → Pages → Build and deployment → Source 选 Deploy from a branch → Branch 选 `main`、文件夹选 `/docs` → Save**。

下载页地址：https://xiaofeiya520.github.io/CatTV-iOS/download/

### 3. 加签名 workflow

`.github/workflows/sign-enterprise.yml` 需要仓库主人（或浏览器登录后）在 GitHub 网页上创建：
仓库 **Actions → New workflow → set up a workflow yourself**，文件名填 `sign-enterprise.yml`，粘贴本地同名文件内容，Commit。

## 每次发新版

1. 正常改代码、升 `project.yml` 里的 `MARKETING_VERSION`，推到 `main`。
2. 仓库 **Actions → Enterprise Sign CatTV → Run workflow → Run workflow**。
3. 等绿勾。签名好的 IPA 会覆盖发布到固定 Release `enterprise-latest`，下载页的版本和 manifest 会自动更新。
4. 把下载页链接发给别人：https://xiaofeiya520.github.io/CatTV-iOS/download/

## 别人怎么装

1. 用 Safari 打开下载页，点「点此安装」。
2. 第一次打开提示未受信任时：**设置 → 通用 → VPN 与设备管理** → 点企业开发者 →「信任」。
3. 装过自签版的先删旧版再装（数据会一起删）。

## 注意

- 企业证书被苹果吊销或过期后，已装的 App 会打不开，需要换证书重新签名发布。
- 企业分发按苹果规则只限企业内部员工使用，公开分发有被吊销的风险。
- Secrets 一旦填好，任何能往 `main` 推代码或手动跑 workflow 的人都能用这张证书签名，注意仓库权限。
