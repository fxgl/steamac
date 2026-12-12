@echo off
set key=HKLM\Software\Khronos\Vulkan\Drivers
for %%b in (32 64) do (
    reg add %key% /reg:%%b /v "%SystemRoot%\system32\dzn_icd.json" /t REG_DWORD /d 0 /f || exit /b 1
    reg add %key% /reg:%%b /v "%SystemRoot%\system32\winevulkan.json" /t REG_DWORD /d 1 /f || exit /b 1
)
