# Operator-managed 认证：installer 输入契约

CubeStack 的 Keycloak、SpiceDB、IAM 由 `cubestack-operator` 组件交付。公共
`cubestack-installer` 只负责安装层输入校验；真正生成 `CubeStackCluster` CR、创建
组件 Secret 的代码在版本树私有平台模块中。

本契约用于让 installer 在调用版本树模块之前尽早发现错误配置；它**不替代** operator
组件自身的校验，也不负责创建 Secret。

## 前置条件

启用 `CUBESTACK_AUTH_ENABLED=true` 时：

- `CUBESTACK_OPERATOR_ENABLED=true`
- `CERT_MANAGER_ENABLED=true`（Gateway HTTPS 证书由 kubespray cert-manager addon 签发）
- `KEYCLOAK_ENABLED=false`（旧的 Keycloak addon 占位已弃用，不能与 operator-managed auth 同时启用）
- 使用包含私有 `modules/` 的 release 版本树，且该版本树必须声明认证配置契约：
  `modules/auth-contract` 中含 `version=1`。未声明契约的版本树会被 installer 在安装计划阶段
  fail-fast 拒绝，避免“安装成功但认证组件没有被任何模块部署”。公共发布树没有 operator
  组件编排，也会直接报错。

## 配置项

| 变量 | 默认值 | 说明 |
|---|---|---|
| `CUBESTACK_AUTH_ENABLED` | `false` | 总开关。 |
| `CUBESTACK_AUTH_EXTERNAL_URL` | 空 | Keycloak 外部访问基地址，含**非根** Gateway 子路径，例如 `https://auth.example.com/auth`；必须使用 `https://`，只允许一个尾斜杠，不能包含 `//`，也不能指向 `localhost` 或集群内 Service。 |
| `CUBESTACK_AUTH_REALM` | `cubestack` | Keycloak realm，只允许字母、数字、点、下划线和连字符。 |
| `CUBESTACK_AUTH_PROXY_TRUSTED_ADDRESSES` | 空 | 公网 Gateway 代理的稳定来源 IP/CIDR 列表，逗号分隔；不接受 hostname、port、`0.0.0.0/0`、`::/0`；也不接受 masking 后仍包含未指定地址的写法（如 `0.0.0.1/1`、`::1/1`）。 |

以下两项由 installer 派生并导出，不应手工填写：

| 变量 | 派生规则 |
|---|---|
| `CUBESTACK_AUTH_GATEWAY_PATH` | `CUBESTACK_AUTH_EXTERNAL_URL` 的路径部分（去尾部 `/`）。 |
| `CUBESTACK_AUTH_ISSUER` | `<CUBESTACK_AUTH_EXTERNAL_URL>/realms/<CUBESTACK_AUTH_REALM>`。 |

示例：

```bash
CUBESTACK_OPERATOR_ENABLED=true
CERT_MANAGER_ENABLED=true
CUBESTACK_AUTH_ENABLED=true
CUBESTACK_AUTH_EXTERNAL_URL=https://auth.example.com/auth
CUBESTACK_AUTH_REALM=cubestack
CUBESTACK_AUTH_PROXY_TRUSTED_ADDRESSES=10.0.0.0/8
```

## 版本树 operator 模块需要消费的派生值

版本树私有模块应使用 installer 导出的值，避免重新推导或与 CR 配置漂移。认证域名还必须
加入 `spec.global.tls.hosts`，否则 Gateway 证书不会覆盖该外部主机：

| operator / Secret 字段 | installer 来源 |
|---|---|
| `spec.components.keycloak.values.hostname` | `CUBESTACK_AUTH_EXTERNAL_URL` |
| `spec.components.keycloak.values.gateway.path` | `CUBESTACK_AUTH_GATEWAY_PATH` |
| `spec.components.keycloak.values.gateway.realm` | `CUBESTACK_AUTH_REALM` |
| `spec.components.keycloak.values.proxyTrustedAddresses` | `CUBESTACK_AUTH_PROXY_TRUSTED_ADDRESSES` |
| `iam-secrets.keycloak-issuer` | `CUBESTACK_AUTH_ISSUER` |
| `iam-secrets.keycloak-realm` | `CUBESTACK_AUTH_REALM` |
| `iam-secrets.keycloak-url` | 集群内 Keycloak Service URL |
| `iam-secrets.keycloak-client-id` | `cubestack-iam` |

版本树模块还需要创建/注入：

- `cubestack-system/iam-secrets`：`keycloak-url`、`keycloak-issuer`、`keycloak-realm`、
  `keycloak-client-id`、`keycloak-client-secret`、`keycloak-admin-client-secret`、
  `service-jwt-secret`、`service-tokens`、`spicedb-endpoint`、`spicedb-token`
- `cubestack-system/keycloak-bootstrap-admin`：`username`、`password`
- `cubestack-auth/keycloak-admin`：`username`、`password`
- sharedpg 生成的数据库 Secret：`keycloak-db`、`iam-db`、`spicedb-db`

上述 Secret 的生命周期和生成策略由版本树模块负责，本次 installer 变更只定义输入与
派生值契约。

## 校验入口

认证预检由 `platform_auth_validate` 统一执行：

- `deploy-cluster.sh` 在计划确定后、`--fresh` 清状态/提权/SSH/优雅卸载之前调用；即使配置有误
  也不会先卸载现有平台组件。
- `--upgrade-dry-run` 与正式升级共用同一校验（包括目标 release 的 `auth-contract` 检查），并都先按
  `cluster.conf → release.env` 的顺序加载版本树配置。
- `54_platform_modules.sh` 在进入私有平台层前再次校验，覆盖直接调用平台模块的路径。
- 预检解析到的版本树 `modules/` 目录会导出为 `CUBESTACK_PLATFORM_MODULES_DIR`，后续适配层和
  私有 `deploy.sh` 使用同一目录，避免预检命中 release 同级 modules、安装却回退到源码树。
- 主流程认证预检在隔离 subshell 中加载目标配置，只带回认证结果和选定平台目录，不回写已被归一/用于计划的
  `CEPH_MODE` 等配置。
- 升级 dry-run 会把已解析的认证/运行时开关写成临时生效配置交给 release，避免 release 重读原始
  `cluster.conf` 后 URL/realm/issuer 与预检结果不一致；该临时文件 0600 权限并在退出时删除。
- 平台模块相对路径在预检、适配器和 dry-run 中统一解析为绝对路径，避免 `cd` 后相对路径二次拼接失败。
- 平台配置重载会保留 installer 已选定的 `OFFLINE_FILES_ROOT` / `CUBESTACK_RELEASE` / `modules/` 等运行参数，
  只从目标版本树读取 `release.env`；`CERT_MANAGER_ENABLED` 在重载后重新归一，避免 `cluster.conf` 字面量把
  `--release` 目标或 cert-manager 开关改回旧/大写值。
- 卸载流程不执行该校验，以免坏配置阻塞清理。

校验失败时安装中止，不调用私有 `deploy.sh`。本地回归：

```bash
bash deployments/scripts/tools/tests/test-auth-config.sh
bash deployments/scripts/tools/tests/test-platform-modules-adapter.sh
```
