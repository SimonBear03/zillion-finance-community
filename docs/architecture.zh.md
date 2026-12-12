# 社区版架构

[English](architecture.md) | 中文

本地 MCP 进程从 PostgreSQL 读取安装实例的所有者。Finance 共用操作目录提供工具定义，共用存储层先验证账簿所有权，再调用会计操作。官方服务使用自己的 Account 和 Gateway 适配器，共享同一引擎和迁移链。

启动器运行私有 Docker 容器，并通过标准输入输出调用 MCP 服务。数据库保存在命名卷中。仓库及解压后的发行目录名为 zillion-finance-community。启动命令为 zillion-finance-community。实例配置保存在 ~/.zillion-finance-community/ 目录中。

2.1.1 的对账分组提供带符号的最小货币单位合计、来源、账户与日期范围。每个方案单独统计异常，不同方案之间可能重叠。关联流水仅提示可能的退款或转账，不能授权记账。验证包括有效分摊，按不同来源行统计重复标识。重复标识关联多笔分录可能是合理分摊，需要复核。
