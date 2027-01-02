@echo off
rem conduct for PowerShell and cmd. conduct is an sh script, so this starts
rem Git Bash on the sh launcher next to this file. bash.exe is named by full
rem path: a bare "bash" can resolve to WSL's System32\bash.exe, which has
rem another HOME and no claude.
setlocal
set "GITBASH=%CLAUDE_CODE_GIT_BASH_PATH%"
if not defined GITBASH set "GITBASH=%ProgramFiles%\Git\bin\bash.exe"
if not exist "%GITBASH%" (
  echo conduct: no Git Bash at "%GITBASH%". Set CLAUDE_CODE_GIT_BASH_PATH to bash.exe. 1>&2
  exit /b 127
)
"%GITBASH%" "%~dp0conduct" %*
exit /b %ERRORLEVEL%
