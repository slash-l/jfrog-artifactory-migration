# sensetime-pypi-demo

最小 PyPI demo 工程，用来验证：

- 从 Artifactory PyPI 仓库下载依赖包
- 本地构建 wheel 和 sdist
- 上传构建产物到 Artifactory PyPI 仓库

## 配置 pip 源

示例 `~/.pip/pip.conf`：

```ini
[global]
index-url = https://admin:<token>@nexus-cit.sensetime.com/repository/poc-pypi-virtual/simple
trusted-host = nexus-cit.sensetime.com
```

## 安装依赖

```bash
python3 -m venv .venv
source .venv/bin/activate
python -m pip install --upgrade pip
python -m pip install -r requirements-dev.txt
python -m pip install .
```

如果私服里还没有 `setuptools` 或 `wheel`，可以先在虚拟环境里安装好构建工具，再关闭构建隔离安装 demo：

```bash
python -m pip install --upgrade pip setuptools wheel
python -m pip install --no-build-isolation .
```

## 运行 demo

```bash
sensetime-pypi-demo
```

## 构建

```bash
python -m build
```

构建产物会生成在 `dist/` 目录：

```text
dist/
  sensetime_pypi_demo-0.1.0-py3-none-any.whl
  sensetime_pypi_demo-0.1.0.tar.gz
```

## 上传到 Artifactory PyPI

先参考 `.pypirc.example` 创建 `~/.pypirc`，然后执行：

```bash
python -m twine upload --repository artifactory-pypi dist/*
```

也可以不写 `~/.pypirc`，直接通过环境变量上传：

```bash
TWINE_USERNAME=admin \
TWINE_PASSWORD=<token> \
python -m twine upload \
  --repository-url https://nexus-cit.sensetime.com/repository/slash-pypi-local/ \
  dist/*
```
