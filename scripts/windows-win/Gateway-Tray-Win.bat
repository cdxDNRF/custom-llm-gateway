@echo off
rem ============================================================
rem  启动 dsh-llm-gateway 系统托盘图标（若网关未运行则顺带拉起）
rem  双击本脚本无驻留黑框，右下角托盘图标支持右键重启/启停/关闭/打开控制台。
rem ============================================================
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Start-Gateway-Win-Silent.ps1" -NoOpenOnRunning
