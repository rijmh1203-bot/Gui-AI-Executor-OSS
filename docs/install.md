# Install, update and remove

Windows with PowerShell 7.4+ and Git for Windows is the intended support target. Use `pwsh` and run `git --version` before starting. Install [PowerShell](https://learn.microsoft.com/powershell/scripting/install/installing-powershell-on-windows) or [Git for Windows](https://git-scm.com/install/windows) from its official distribution if it is missing. The tool needs a writable install folder and write access to projects whose memory you initialize. Running without administrator access is the normal setup.

## Install from a release archive

1. Download the [v0.7.0-rc.1 ZIP](https://github.com/rijmh1203-bot/Gui-AI-Executor-OSS/releases/download/v0.7.0-rc.1/Gui-AI-Executor-OSS-0.7.0-rc.1.zip) and [SHA256SUMS.txt](https://github.com/rijmh1203-bot/Gui-AI-Executor-OSS/releases/download/v0.7.0-rc.1/SHA256SUMS.txt) into the same directory.
2. Compare the ZIP hash with the provided file before extraction. A checksum verifies integrity against a trusted copy of the checksum.

   ```powershell
   $archive = '.\Gui-AI-Executor-OSS-0.7.0-rc.1.zip'
   $digest = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash
   $expected = (Get-Content -LiteralPath SHA256SUMS.txt -TotalCount 1).Split(' ')[0]
   if ($digest -ine $expected) { throw 'Archive checksum mismatch' }
   Unblock-File -LiteralPath $archive
   Expand-Archive -LiteralPath $archive -DestinationPath '.\gui-executor-0.7.0-rc.1'
   .\gui-executor-0.7.0-rc.1\gui-executor.ps1 Doctor
   ```

3. Open PowerShell at your project root and invoke the tool by its full path. Try the [quickstart](quickstart.md).

`Unblock-File` applies to the verified ZIP. If organizational execution policy still blocks scripts, follow your organization’s approved review and execution procedure. The installation has no system-wide setup script.

## Update and roll back

Extract the new version into a new folder and run `Doctor` and `Verify` from that folder. Finish active budget sessions on the version that started them. Keep the prior folder as a rollback point and point your commands at it if the new version fails. `.gui-executor` lives in the project and is shared by versions, so back up any memory files you intend to modify during an upgrade. Runtime ledgers belong to their installation folders.

To uninstall, archive runtime logs you need and remove only the extracted tool folder. Project memory is independent and can be retained for handoffs.
