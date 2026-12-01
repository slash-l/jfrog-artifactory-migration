## Apt 仓库 POC 目标
通过 nexus 原有域名 访问 JFrog Artifactory apt 仓库

## 客户端测试机
IP：10.192.68.52
操作系统：Ubuntu 22.04.2

修改 /etc/hosts（临时配置）
```
10.192.68.52 nexus-cit.sensetime.com
```

## 配置 & 验证
/etc/apt/sources.list 添加以下配置
```
deb [trusted=yes] https://admin:<token>@nexus-cit.sensetime.com/repository/poc-apt-remote jammy main universe
```

```
apt-get update

apt-cache policy tree
```

![alt text](image.png)


