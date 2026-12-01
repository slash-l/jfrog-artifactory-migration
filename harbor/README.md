# Harbor 数据迁移
## 1. 迁移目标

将 Harbor project 下的镜像和 Helm Charts 迁移到 Artifactory 的 OCI 类型仓库，并迁移 Harbor 用户权限数据。

## 2. 迁移方案

使用 `harbor-migration.sh` 调用 Harbor API 获取 project、repository、tag、Helm Chart、用户、用户组、机器人账号和权限信息。

镜像通过 `skopeo copy` 复制到 Artifactory OCI 仓库。

Helm Chart 会从 Harbor 下载 `.tgz` 包，并通过 Helm OCI 推送到同一个 Artifactory OCI 仓库。

## 3. 迁移步骤
### 3.1 数据迁移
#### 3.1.1 检查依赖

执行脚本前需要安装以下命令：

```bash
curl --version
jq --version
skopeo --version
helm version
```

#### 3.1.2 初始化认证配置

首次使用需要先执行交互式认证配置：

```bash
./harbor-migration.sh config
```

按提示输入 Harbor 信息：

```text
HARBOR_URL
HARBOR_USER
HARBOR_PASS
```

Harbor 认证成功后，再输入 JPD 信息：

```text
JPD_URL
JPD_USER
JPD_PASSWORD
```

脚本会使用 `JPD_USER/JPD_PASSWORD` 检查 Artifactory Basic 认证。创建 JFrog 用户需要 Access API Token，因此脚本会继续提示输入：

```text
JPD_ACCESS_TOKEN
```

这个 token 需要在 JFrog UI 中创建，权限需要能调用 Access 用户 API。

测试环境如果是 HTTP，可以输入：

```text
JPD_URL: http://10.192.68.52:8082
```

正式环境如果是 HTTPS，可以输入：

```text
JPD_URL: https://<jpd-domain>
```

配置成功后会生成本地认证文件：

```text
.harbor-migration.conf
```

该文件权限为 `600`，已通过 `.gitignore` 忽略，不要提交到代码仓库。

#### 3.1.3 执行迁移

迁移单个 Harbor project：

```bash
./harbor-migration.sh mi oasys
```

迁移多个 Harbor project，使用逗号分隔：

```bash
./harbor-migration.sh mi oasys,project2,project3
```

迁移时会自动处理同一个 project 下的两类数据：

```text
镜像      -> Artifactory OCI 仓库，仓库名为 <project>
Helm包    -> Artifactory OCI 仓库，仓库名为 <project>
```

例如 Harbor 的 `ourdata` project 中同时存在镜像和 Helm Chart，都会迁移到 Artifactory OCI 仓库 `ourdata`。

Helm Chart 迁移后可以通过 Helm OCI 下载：

```bash
helm pull oci://<jpd-registry>/ourdata/<chart-name> --version <chart-version>
```

如果没有先执行认证配置，直接执行迁移会提示：

```text
ERROR: 未发现认证配置，请先执行: ./harbor-migration.sh config
```

#### 3.1.4 迁移结果

脚本结束后会先输出本次迁移列表，再输出本次迁移小结。

当存在成功镜像时，会显示：

```text
SUCCESS IMAGE LIST:
```

当存在失败镜像时，会显示：

```text
FAILED IMAGE LIST:
```

如果失败数量为 `0`，不会显示 `FAILED IMAGE LIST:`。

当存在成功 Helm Chart 时，会显示：

```text
SUCCESS HELM CHART LIST:
```

当存在失败 Helm Chart 时，会显示：

```text
FAILED HELM CHART LIST:
```

如果失败 Helm Chart 数量为 `0`，不会显示 `FAILED HELM CHART LIST:`。

最后输出本次迁移小结：

```text
Summary:
镜像成功: <image_success_count>
镜像失败: <image_failed_count>
Helm 成功: <helm_success_count>
Helm 失败: <helm_failed_count>
总成功: <total_success_count>
总失败: <total_failed_count>
```

本次运行日志保存在：

```text
logs/harbor-migration/success.log
logs/harbor-migration/failed.log
logs/harbor-migration/helm-success.log
logs/harbor-migration/helm-failed.log
```

### 3.2 用户权限迁移
#### 3.2.1 执行迁移

迁移 Harbor 用户、用户组、机器人账号和权限数据：

```bash
# 全量迁移用户
./harbor-migration.sh ms

# 迁移 harbor 某个具体 project 下的用户
./harbor-migration.sh ms project HARBOR_PROJECT_NAME

# 对已存在的用户重新检查和同步项目权限
./harbor-migration.sh ms project HARBOR_PROJECT_NAME --noskip

# 迁移 harbor 某个具体用户
./harbor-migration.sh ms user HARBOR_USER_NAME
```

也可以只迁移某个直接项目成员及其所在项目的权限，或只迁移某个项目的直接用户成员：

```bash
./harbor-migration.sh ms user gaorui
./harbor-migration.sh ms project sdk-online-service
```

脚本为每个项目维护 `<project>-permission`，在已有目标上合并指定用户、保留其他用户、组及资源配置。项目模式默认跳过 JFrog 已存在的用户及其权限；加 `--noskip` 后会重新检查并同步已有用户的项目权限。单用户和全量模式仍会检查已有用户的项目权限。目标仓库必须已存在；未知角色、仓库或 API 错误会写入失败日志。角色映射：Guest/Limited Guest 为 read；Developer 为 read、annotate、write；Maintainer 增加 delete；Project Admin 再增加 managedXrayMeta 和 manage。该同步只处理直接添加到 Harbor 项目的用户，不展开用户组成员，也不删除 Harbor 中已移除的成员在 JFrog 的授权；JFrog 其他授权仍会叠加。执行期间请避免并发修改同名 Permission Target，因为更新会替换完整目标。

Harbor robot 账号迁移到 JFrog 时默认保留原始用户名，例如：

```text
robot$ourdata+jfrog-poc
```

脚本通过 JFrog Access API 创建用户，用户名放在 JSON body 中传递，避免 `+` 在 URL path 中被解析为空格：

```text
POST /access/api/v2/users
```

脚本检查用户是否存在时会对查询参数做 URL 编码，例如：

```text
GET /access/api/v2/users?username=robot%24ourdata%2Bjfrog-poc
```

如果没有先执行认证配置，直接执行迁移会提示：

```text
ERROR: 未发现认证配置，请先执行: ./harbor-migration.sh config
```

迁移时 `[PERF]` 日志显示阶段和项目进度，以及每次 API 请求开始、HTTP 状态和耗时；详细日志保存在 `logs/harbor-migration/identity-performance.log`，每次运行会清空。单用户模式按用户名查询 Harbor 用户，并按用户名过滤各项目成员；由于仍需遍历所有可见项目，项目很多时仍可能耗时较长。日志包含服务器地址和项目名，但不记录密码、Token 或请求体。

#### 3.2.2 迁移结果

脚本结束后会输出用户权限迁移小结：

```text
Identity Summary:
成功: <success_count>
跳过: <skipped_count>
已存在: <existing_count>
失败: <failed_count>
```

如果用户、用户组或权限迁移存在失败记录，会继续输出：

```text
FAILED IDENTITY LIST:
```

本次运行日志保存在：

```text
logs/harbor-migration/identity-success.log
logs/harbor-migration/identity-failed.log
logs/harbor-migration/identity-skipped.log
logs/harbor-migration/identity-existing.log
```


