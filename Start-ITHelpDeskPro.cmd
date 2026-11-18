@echo off
rem IT Help Desk Pro - portable launcher (no installation). Asks for Administrator rights (UAC).
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process powershell.exe -Verb RunAs -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-STA','-WindowStyle','Hidden','-File','\"%~dp0IT-HelpDeskPro.ps1\"'"
