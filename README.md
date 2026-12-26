# China-ISP
China ISP ACL for Bind9

`time` 保存上游数据的更新时间，用于判断是否需要更新 ACL。`heartbeat` 保存
最近一次 workflow 运行的时间；每次运行都会更新并提交它（即使上游没有新数据），
以免仓库连续 60 天没有活动而被 GitHub 禁用定时任务。
