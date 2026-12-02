# Remote-SSH 管道执行守卫 v6：本文件整段追加到远端用户 profile（Documents\WindowsPowerShell\profile.ps1）末尾，幂等部署由 remote-install-common.ps1 完成。
# 触发条件：stdin 是管道且进程无命令行参数 = Remote-SSH 把连接脚本经 stdin 喂给裸 powershell REPL 执行；带参数/命令的会话与交互登录不受影响。
# v6：stdin 改用 OpenStandardInput 裸流同步读取。v5 的 [Console]::In.ReadLine 在 B 服务器 sshd 管道上会偶发永久阻塞，使官方脚本尚未执行、Remote-SSH 就在 32 秒后超时；同一主机的安装引导已实证裸流同步 Read 可靠。stdout 继续由 AutoFlush StreamWriter 逐次刷出，避免握手标记滞留在 4KB 块缓冲中。
# 注意：守卫标记行尾注释的 v6 是幂等版本号，改动逻辑必须同步升号；remote-install-common.ps1 自动从本文件提取版本，不要在另一处手写版本。

$守卫标记 = 'Remote-SSH 管道执行守卫 v6' # 幂等标记与版本号（勿删本行）：标记必须留在代码行尾注释里（整行注释会被载荷的去注释步骤剥掉，标记丢失会导致每连一次就重贴一份守卫）
if ([Console]::IsInputRedirected -and ([Environment]::GetCommandLineArgs().Count -eq 1)) {
	# stdout 换为 AutoFlush 的 StreamWriter：握手标记（listeningOn 等）不足触发 PowerShell 默认的 4KB 块刷新，必须逐行即刷。
	$原始输出 = [Console]::OpenStandardOutput()
	$自动刷写器 = New-Object System.IO.StreamWriter($原始输出, [System.Text.Encoding]::UTF8)
	$自动刷写器.AutoFlush = $true
	[Console]::SetOut($自动刷写器)
	$守卫标识 = [guid]::NewGuid().ToString('N').Substring(0,8)
	$临时脚本 = Join-Path $env:TEMP ('vscode-guard-' + $守卫标识 + '.ps1')
	$守卫轨迹 = $临时脚本 + '.trace.log'
	function 写-守卫轨迹([string]$阶段) {
		# 只记阶段、PID 与字节数，绝不记录含连接令牌的脚本正文；轨迹写失败绝不能影响连接。
		try { [System.IO.File]::AppendAllText($守卫轨迹, ('{0:o} PID={1} {2}' -f [DateTime]::UtcNow, $PID, $阶段) + [Environment]::NewLine, [System.Text.Encoding]::UTF8) } catch { }
	}
	写-守卫轨迹 '守卫已触发，开始读取原始标准输入'
	$原始输入 = [Console]::OpenStandardInput()
	$载荷流 = New-Object System.IO.MemoryStream
	$读缓冲 = New-Object byte[] 8192
	try {
		# 同步 Read 是有意为之：B 服务器 sshd 管道上的 ReadAsync 与 [Console]::In 都曾出现永不返回；本地终止 SSH 后管道断开，同步 Read 会返回 0 或异常，不会留下永久孤儿。
		while ($true) {
			$读到 = $原始输入.Read($读缓冲, 0, $读缓冲.Length)
			if ($读到 -le 0) { break }
			$载荷流.Write($读缓冲, 0, $读到)
		}
	} catch {
		写-守卫轨迹 ('标准输入读取失败：' + $_.Exception.Message)
		[Console]::Out.WriteLine('Remote-SSH 管道守卫读取标准输入失败: ' + $_.Exception.Message)
		exit 1
	}
	写-守卫轨迹 ('标准输入已到 EOF，共 ' + $载荷流.Length + ' 字节')
	$载荷流.Position = 0
	# 在内存副本上解码，不让 StreamReader 再接触有故障史的 Console.In；自动识别 UTF-8 BOM，保持官方脚本原有文本。
	$解码器 = New-Object System.IO.StreamReader($载荷流, [System.Text.Encoding]::UTF8, $true)
	$脚本文本 = $解码器.ReadToEnd()
	$解码器.Dispose()
	$原始输入.Dispose()
	if ([string]::IsNullOrWhiteSpace($脚本文本)) {
		写-守卫轨迹 '标准输入为空，拒绝执行'
		[Console]::Out.WriteLine('Remote-SSH 管道守卫收到空脚本。')
		exit 1
	}
	# EOF 到达才落盘执行：Remote-SSH 的 type 管道会关闭 stdin；在当前进程内点源执行，保留官方脚本对 $PID 与退出语义的假设。
	[System.IO.File]::WriteAllText($临时脚本, $脚本文本, (New-Object System.Text.UTF8Encoding($true)))
	写-守卫轨迹 '官方脚本已落盘，开始执行'
	$退出码 = 0
	try {
		. $临时脚本
		$退出码 = $LASTEXITCODE
		if ($null -eq $退出码) { $退出码 = 0 }
	} catch {
		写-守卫轨迹 ('官方脚本异常：' + $_.Exception.Message)
		[Console]::Out.WriteLine('脚本异常: ' + $_.Exception.Message)
		$退出码 = 1
	}
	写-守卫轨迹 ('官方脚本执行结束，退出码 ' + $退出码)
	Remove-Item -LiteralPath $临时脚本 -Force -ErrorAction SilentlyContinue
	Remove-Item -LiteralPath $守卫轨迹 -Force -ErrorAction SilentlyContinue
	exit $退出码
}
$守卫结束 = 1 # 守卫块结束标记（勿删本行）
