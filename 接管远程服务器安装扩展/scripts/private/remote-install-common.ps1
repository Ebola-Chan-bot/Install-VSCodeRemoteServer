# 远程安装脚本（通用版）
# 要求远程 PowerShell 3.0+
# 此文件通过主脚本上传到远程主机执行，__占位符__ 会在上传前被替换为实际值。

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
# 关闭内置进度条：Invoke-WebRequest 的进度条靠移动光标反复重绘，在 SSH 会话里会把已输出的中文行重绘错乱（每个汉字重影、行首留大段空格），本脚本的关键进度均有自打印文本，不需要进度条
$ProgressPreference = 'SilentlyContinue'
# 后台历史清理的完成标记：清理改由脱离本会话的后台进程执行，它往报告文件写完本标记就说明那一轮已结束，下一轮据此判定能否回放
$script:历史清理完成标记 = '__清理完成__'

function 取-系统架构标识 {
	$原始架构 = if ($env:PROCESSOR_ARCHITEW6432) {
		$env:PROCESSOR_ARCHITEW6432
	} elseif ($env:PROCESSOR_ARCHITECTURE) {
		$env:PROCESSOR_ARCHITECTURE
	} else {
		$null
	}

	if ([string]::IsNullOrEmpty($原始架构) -or $原始架构.Trim().Length -eq 0) {
		throw '未能自动检测远程系统架构。'
	}

	switch ($原始架构.ToUpperInvariant()) {
		'AMD64' { return 'win32-x64' }
		'X64' { return 'win32-x64' }
		'ARM64' { return 'win32-arm64' }
		default { throw ('暂不支持的远程系统架构: {0}' -f $原始架构) }
	}
}

function 取-安装目录 {
	param(
		[string]$通道,
		[string]$版本提交号
	)

	# 新版 exec server 布局：<数据目录>\cli\servers\<质量名>-<提交号>\server
	# 旧版 bin\<提交号> 布局已不再写入（Remote-SSH 的 CLI 只认新布局）
	$质量名 = if ($通道 -eq 'insider') { 'Insiders' } else { 'Stable' }
	$数据目录 = if ($通道 -eq 'insider') {
		Join-Path $HOME '.vscode-server-insiders'
	} else {
		Join-Path $HOME '.vscode-server'
	}

	return Join-Path $数据目录 ('cli\servers\{0}-{1}\server' -f $质量名, $版本提交号)
}

function 取-CLI安装信息 {
	param(
		[string]$通道,
		[string]$版本提交号,
		[string]$架构
	)

	# Remote-SSH 引导的契约：数据根目录下需存在 <cli名>-<提交号>[.exe]，cli 名稳定版为 code、预览版为 code-insiders；Windows 的 CLI 下载 artifact 为 cli-win32-<短架构>（如 cli-win32-x64），与服务器压缩包的 win32-x64 标识不同，需去掉 win32- 前缀取短架构；包内可执行文件不带提交号，落地后按上述规则重命名
	$cli基础名 = if ($通道 -eq 'insider') { 'code-insiders' } else { 'code' }
	$cli落地名 = ('{0}-{1}.exe' -f $cli基础名, $版本提交号)
	$短架构 = $架构 -replace '^win32-', ''
	$数据目录 = if ($通道 -eq 'insider') {
		Join-Path $HOME '.vscode-server-insiders'
	} else {
		Join-Path $HOME '.vscode-server'
	}

	return [pscustomobject]@{
		包内可执行名 = ('{0}.exe' -f $cli基础名)
		落地路径 = (Join-Path $数据目录 $cli落地名)
		下载地址 = ('https://update.code.visualstudio.com/commit:{0}/cli-win32-{1}/{2}' -f $版本提交号, $短架构, $通道)
	}
}

function 安装-远程CLI {
	param(
		[pscustomobject]$CLI信息
	)

	# 仅补装缺失的 CLI（Remote-SSH 引导仅做文件存在性检查，存在即视为已安装）；CLI 压缩包约 30MB，直接整包下载，无需断点续传；失败无限重试，重试时刻对齐到下个汇报周期（见下方「单一时钟」注释）
	# VS Code 连接时的官方引导会与本脚本并行下载并启动同名 CLI：运行中的 exe 被系统锁定、无法覆盖，只复制不复查会永远报"文件被占用"并无限重试，故每轮重试前与失败后都复查落地文件，只要它已出现即视为安装完成（文件名含提交号，同名即同版本，无需覆盖）
	# 落位用改名而非复制：解包目录与目标同在数据目录下，改名是原子操作，中断也不会留下残缺 exe 占着正式名而被误判为已安装
	if (Test-Path -LiteralPath $CLI信息.落地路径) {
		Write-Host ('CLI 已存在，跳过安装: {0}' -f $CLI信息.落地路径)
		return
	}

	$数据目录 = Split-Path -Parent $CLI信息.落地路径
	New-Item -ItemType Directory -Force $数据目录 | Out-Null
	# 私有在途名（<包名>.downloading-<PID>）：CLI 补装落到数据目录下的固定文件名 vscode-cli-<名>.zip，同样只按提交号、不带会话唯一性——Remote-SSH 超时重试造成两条会话重叠时两边 Invoke-WebRequest 抢同一文件，报 being used by another process 后整轮作废。每会话写自己那份；展开-CLI压缩包 的 finally 会把包删掉，不残留
	$cli压缩包路径 = Join-Path $数据目录 ('vscode-cli-{0}.zip.downloading-{1}' -f [System.IO.Path]::GetFileNameWithoutExtension($CLI信息.落地路径), $PID)
	# 顺手扫旧版留下的孤儿包：以前所有会话共写固定名 vscode-cli-<名>.zip，任一会话下载/解包失败退出就把它留在数据目录里（2026-10-23 实测：该目录里躺着 3 个共约 19MB 的旧包，永不会被回收）。只清 6 小时未动且仍是旧命名的，新版私有在途名不匹配此过滤也不会被碰
	$陈旧下限 = (Get-Date).AddHours(-6)
	foreach ($遗 in @(Get-ChildItem -LiteralPath $数据目录 -Filter 'vscode-cli-*.zip' -Force -ErrorAction SilentlyContinue)) {
		if ($遗.LastWriteTime -lt $陈旧下限) { Remove-Item -LiteralPath $遗.FullName -Force -ErrorAction SilentlyContinue }
	}

	$重试次数 = 0
	# 下载地址只在首次尝试时公布一次：无限重试下每轮都重刷整条 URL 会把日志淹掉
	$地址已公布 = $false
	# 单一时钟（汇报周期既是打印节奏也是重试节奏）：一次中断只打一条中断行（它就是本轮的汇报），重试等到下个汇报周期，不再有写死的固定等待秒数、也不另立一套事件周期。本函数是整包下载（无分块进度），失败即本轮毫无进展，故每轮失败都把周期放宽一档（与「总量未知只增不减」同规则），避免瞬时失败把日志刷成每秒一条；放宽不设上限（中途越糟间隔越长，成功一轮后由 下次汇报间隔 按真实速度自适应收回）
	# 报告周期秒数 与 上次汇报时刻 均在重试循环外初始化（断点续传时继承上一段的节奏，不从 1 秒重新开始）。
	# 上次汇报时刻必须用现实时刻初始化，绝不能用 [datetime]::MinValue：那样 ($此刻 − 上次汇报时刻).TotalSeconds ≈ 6.4e10，catch里的 [int] 转换会抛 InvalidCastIConvertible — 异常从 catch 逸出会穿透重试循环，整条下载当场中止（实测缺陷，已由 _probe 自检拦下）
	$报告周期秒数 = 1
	$上次汇报时刻 = Get-Date
	$等待秒数 = 1
	while ($true) {
		$重试次数++
		# 重试前复查：并行的官方引导可能已把 CLI 装好（甚至已启动），此时安装实际已完成，直接收尾退出，不再徒劳下载 30MB 后必然复制失败
		if (Test-Path -LiteralPath $CLI信息.落地路径) {
			Write-Host ('CLI 已就位（并行安装完成），跳过安装: {0}' -f $CLI信息.落地路径)
			return
		}
		try {
			# 起始行只在首次打一次（含下载地址）；其后每轮不再回显，重试事实由 catch 里受节的出口带出
			if (-not $地址已公布) {
				$地址已公布 = $true
				Write-Host ('[远程自下载-CLI] 开始下载远程 CLI: {0}' -f $CLI信息.下载地址)
			}
			Invoke-WebRequest -Uri $CLI信息.下载地址 -OutFile $cli压缩包路径 -UseBasicParsing

			展开-CLI压缩包 -压缩包路径 $cli压缩包路径 -CLI信息 $CLI信息

			Write-Host ('远程 CLI 安装完成: {0}' -f $CLI信息.落地路径)
			return
		} catch {
			$中断原因 = $_.Exception.Message
			# 原因末尾常自带句号，直接接模板分隔符会拼出「。，」这种错标点，统一剥掉尾部标点与空白
			$中断原因 = $中断原因.TrimEnd('。', '.', '，', ',', '；', ';', '！', ' ', "`r", "`n")
			$此刻 = Get-Date
			# 整包下载失败即本轮毫无进展：周期放宽一档（下限 1 秒，放宽不设上限）
			$报告周期秒数++
			# 异常只记录不抢先打印：等到下个汇报周期再汇报，汇报后立即重试，不在汇报后再叠一段等待。
			$等待秒数 = [Math]::Max(1, [int][Math]::Ceiling($报告周期秒数 - ($此刻 - $上次汇报时刻).TotalSeconds))
			Start-Sleep -Seconds $等待秒数
			$上次汇报时刻 = Get-Date
			Write-Host ('[远程自下载-CLI] 上个汇报周期内第 {0} 次 CLI 下载中断：{1}。本次汇报即重试' -f $重试次数, $中断原因)
			# 失败后复查：报"被另一进程占用"通常就是并行引导已把 CLI 装好并在运行，此时安装实际已完成，视为成功收尾而非无限重试
			if (Test-Path -LiteralPath $CLI信息.落地路径) {
				Write-Host ('CLI 已就位（并行安装完成），视为安装完成: {0}' -f $CLI信息.落地路径)
				return
			}
		}
	}
}

function 展开-CLI压缩包 {
	param(
		[string]$压缩包路径,
		[pscustomobject]$CLI信息
	)

	# 解包 CLI 压缩包并按引导契约落地改名（包内可执行名不带提交号）；解包目录与目标同在数据目录下，改名落位是原子操作，中断也不会留下残缺 exe 占着正式名而被误判为已安装
	$数据目录 = Split-Path -Parent $CLI信息.落地路径
	New-Item -ItemType Directory -Force $数据目录 | Out-Null
	$临时解压目录 = Join-Path $数据目录 ('cli-unpack-{0}' -f ([System.IO.Path]::GetRandomFileName()))
	try {
		确认-ZIP内容 $压缩包路径
		Expand-Archive -Path $压缩包路径 -DestinationPath $临时解压目录 -Force
		$包内路径 = Join-Path $临时解压目录 $CLI信息.包内可执行名
		if (-not (Test-Path -LiteralPath $包内路径)) {
			throw ('CLI 压缩包内未找到 {0}。' -f $CLI信息.包内可执行名)
		}

		Move-Item -LiteralPath $包内路径 -Destination $CLI信息.落地路径 -Force
	} finally {
		Remove-Item $临时解压目录 -Recurse -Force -ErrorAction SilentlyContinue
		Remove-Item $压缩包路径 -Force -ErrorAction SilentlyContinue
	}
}

function 安装-CLI压缩包 {
	param(
		[string]$压缩包路径,
		[pscustomobject]$CLI信息
	)

	# 竞速供给包的一次性落位：VS Code 官方引导可能已并行把 CLI 装好（甚至已启动、目标被系统锁定），先复查再落位；失败再复查，已出现即视为完成（文件名含提交号，同名即同版本）
	if (Test-Path -LiteralPath $CLI信息.落地路径) {
		Write-Host ('CLI 已就位（并行安装完成），跳过安装: {0}' -f $CLI信息.落地路径)
		return
	}
	try {
		展开-CLI压缩包 -压缩包路径 $压缩包路径 -CLI信息 $CLI信息
		Write-Host ('远程 CLI 安装完成: {0}' -f $CLI信息.落地路径)
	} catch {
		if (Test-Path -LiteralPath $CLI信息.落地路径) {
			Write-Host ('CLI 已就位（并行安装完成），跳过安装: {0}' -f $CLI信息.落地路径)
			return
		}
		throw
	}
}

function 竞速-单个产物 {
	param(
		[string]$产物名,
		[string]$下载地址,
		[string]$远程包路径,
		[string]$远程完成标记,
		[string]$本地包路径,
		[string]$本地完成标记,
		[string]$本地取消标记,
		[string]$下载函数文本,
		[string]$供给地址 = '',
		[string]$供给包名 = '',
		[switch]$仅启动
	)

	# 单个产物的竞速：远程自下载（后台作业）与本地下载+上传（由本地模块负责）并行，先完成者获胜，返回 {获胜方;获胜包路径}。
	# 逐产物独立竞速：哪边能下载就由哪边供给，单边断网时另一边照样补上，互不拖累。

	# ===== 成品已完整则直接获胜（存在即视为完成）=====
	# 竞速目录按提交号命名，目录内的包名同名即同版本；成品只会由「下载完整后改名发布」产生，所以见到完整成品就不必再下载一轮（实测 190MB 包在慢网下两边各下一遍纯属浪费带宽）。完整性用 EOCD 快检（见 测试-压缩包完整），旧版直接写成品名留下的截断半成品会在这里被判为不完整而重下。
	if ((Test-Path -LiteralPath $远程包路径) -and (确认-竞速压缩包 $远程包路径 $产物名 '远程自下载')) {
		Remove-Item -LiteralPath $远程完成标记, $本地取消标记 -Force -ErrorAction SilentlyContinue
		New-Item -ItemType File -Force $远程完成标记 | Out-Null
		Write-Host ('[远程自下载-{0}] 远端已有完整自下载成品（{1} 字节），直接判远程自下载获胜，跳过重复下载。' -f $产物名, (Get-Item -LiteralPath $远程包路径).Length)
		# 与下面正常决出路径同一事件行格式：主模块回调就按「竞速决出：X 由远程自下载获胜」按产物粒度击杀对应本地供给。缺这行时本路径直接 return 不走下面的正常决出，本地供给会把已无用的包一路白下完（190MB 产物尤其贵）
		Write-Host ('竞速决出：{0} 由远程自下载获胜（用包 {1}）。' -f $产物名, (Split-Path $远程包路径 -Leaf))
		return [pscustomobject]@{ 获胜方 = '远程自下载'; 获胜包路径 = $远程包路径 }
	}

	# ===== 远端并发隔离：每个会话只写自己的私有在途文件 =====
	# 与本地供给完全同一纪律（在途名 = <成品名>.downloading-<PID>，完成才改名发布）。此前所有会话都直接写 成品名 REMOTE.zip（包名只按提交号、不带会话唯一性），Remote-SSH 超时重试造成两条会话重叠时必然抢同一个文件句柄：实测刷出 20+ 条 `Exception calling "Open" ... because it is being used by another process`，两边都在同一续传点上反复失败。
	$远程在途路径 = ($远程包路径 + '.downloading-' + $PID)
	$远端在途目录 = Split-Path -Parent $远程包路径
	$远端在途过滤 = ((Split-Path -Leaf $远程包路径) + '.downloading-*')
	if (-not (Test-Path -LiteralPath $远程在途路径)) {
		$认领字节 = -1
		foreach ($候 in @(Get-ChildItem -LiteralPath $远端在途目录 -Filter $远端在途过滤 -Force -ErrorAction SilentlyContinue | Sort-Object Length -Descending)) {
			if ($候.FullName -eq $远程在途路径) { continue }
			$属主ID = 0
			if ($候.Name -match '\.downloading-(\d+)') { [void][int]::TryParse($Matches[1], [ref]$属主ID) }
			if ($属主ID -gt 4 -and (Get-Process -Id $属主ID -ErrorAction SilentlyContinue)) {
				# 属主活着就不是遗留：绝对不碰（认领即改名，会把对方的续传点搬走）
				Write-Host ('[远程自下载-{0}] 另一条并发会话也在自下载同一产物（属主 PID {1}，已传 {2} 字节），本会话用自己的私有在途文件，互不干扰。' -f $产物名, $属主ID, $候.Length)
				continue
			}
			if ($认领字节 -lt 0) {
				# 属主已消失的遗留半成品：认领最大的一份续传（省下一轮完整下载）
				try {
					Move-Item -LiteralPath $候.FullName -Destination $远程在途路径 -Force -ErrorAction Stop
					$认领字节 = $候.Length
					Write-Host ('[远程自下载-{0}] 认领遗留半成品续传：{1} 字节（原名 {2}，属主 PID {3} 已消失）。' -f $产物名, $候.Length, $候.Name, $属主ID)
				} catch { }
			} else {
				# 已认领过一份：其余死属主副本内容一致，留着只吃磁盘
				Remove-Item -LiteralPath $候.FullName -Force -ErrorAction SilentlyContinue
			}
		}
	}

	# 清理本端上一轮残留：只删标记（残留标记 = 假获胜）与不完整的成品；本地包/本地标记由本地供给任务管理，不在此处删（可能已先于本脚本完成）
	Remove-Item -LiteralPath $远程完成标记, $本地取消标记 -Force -ErrorAction SilentlyContinue
	if (Test-Path -LiteralPath $远程包路径) {
		Remove-Item -LiteralPath $远程包路径 -Force -ErrorAction SilentlyContinue
	}

	Write-Host ('{0} 竞速：远程自下载与本地下载+上传并行，先完成者用于安装。' -f $产物名)
	# 把断点续传下载函数以文本形式带入后台作业（Start-Job 是独立进程，无法直接调用本脚本函数），保证竞速模式下远程侧仍是断点续传。
	# 注意：Definition 属性不含花括号（函数体以 param(...) 开头），注入时必须自行包上 { }，否则是非法函数声明
	$下载作业 = Start-Job -ArgumentList $下载函数文本, $下载地址, $远程在途路径, $远程包路径, $远程完成标记, $产物名, ([bool]$仅启动) -ScriptBlock {
		param($下载函数文本, $下载地址, $远程在途路径, $远程包路径, $远程完成标记, $产物名, $仅启动)
		$ErrorActionPreference = 'Continue'
		[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
		Invoke-Expression ('function 通过HTTP断点续传下载 { ' + $下载函数文本 + ' }')
		# 端标注：本作业每一行都带上「哪一端哪个产物」，与本地供给的 [本地供给-产物名] 对称（两端的下载行交织在同一份日志里）
		$端标注 = '[远程自下载-{0}]' -f $产物名
		try {
			通过HTTP断点续传下载 -下载地址 $下载地址 -目标路径 $远程在途路径 -端标注 $端标注 -结构化进度 $仅启动
			if ((Test-Path -LiteralPath $远程在途路径) -and ((Get-Item -LiteralPath $远程在途路径).Length -gt 0)) {
				# 发布：先改名到成品名、再写完成标记 —— 顺序不可颠倒，否则会短暂出现「标记在、包不完整」的窗口骗过竞速判定
				try {
					if (Test-Path -LiteralPath $远程包路径) {
						# 并发会话已先行发布同一产物（同目录同提交号，内容等价）：丢自己的副本，直接用已发布的那份
						Remove-Item -LiteralPath $远程在途路径 -Force -ErrorAction SilentlyContinue
						Write-Output ('{0} 并发会话已先发布成品，改用已发布的包（{1} 字节）。' -f $端标注, (Get-Item -LiteralPath $远程包路径).Length)
					} else {
						Move-Item -LiteralPath $远程在途路径 -Destination $远程包路径 -Force -ErrorAction Stop
						Write-Output ('{0} 下载完成，已改名发布成品（{1} 字节）。' -f $端标注, (Get-Item -LiteralPath $远程包路径).Length)
					}
				} catch {
					Write-Output ('{0} 成品名暂不可写入（{1}），本次不写完成标记，等本地供给。' -f $端标注, $_.Exception.Message)
					return
				}
				New-Item -ItemType File -Force $远程完成标记 | Out-Null
				Write-Output ('{0} 远程自下载完成。' -f $端标注)
			} else {
				Write-Output ('{0} 远程自下载结束后未发现完整压缩包，等待本地供给。' -f $端标注)
			}
		} catch {
			Write-Output ('{0} 远程自下载异常终止: {1}' -f $端标注, $_.Exception.Message)
		}
	}
	$供给作业 = $null
	if ($仅启动 -and $供给地址 -ne '' -and $供给包名 -ne '') {
		$供给作业 = Start-Job -ScriptBlock {
			param($下载函数文本, $地址, $产物, $包名, $标记名, $取消标记, $目录)
			$ErrorActionPreference = 'Continue'
			[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
			Invoke-Expression ('function 通过HTTP断点续传下载 { ' + $下载函数文本 + ' }')
			$成品路径 = Join-Path $目录 $包名
			$在途路径 = $成品路径 + '.supplying-' + $PID
			Write-Output ('[本地供给-{0}] 已加入竞速：等待本地包就绪后经转发通道拉取。' -f $产物)
			$就绪 = $false
			$探测地址 = $地址.TrimEnd('/') + '/' + $包名
			while (-not $就绪 -and -not (Test-Path -LiteralPath (Join-Path $目录 $取消标记))) {
				try {
					$请求 = [System.Net.HttpWebRequest]::Create($探测地址)
					$请求.Method = 'HEAD'
					$请求.Timeout = 2000
					$响应 = [System.Net.HttpWebResponse]$请求.GetResponse()
					try { $就绪 = ([int]$响应.StatusCode -eq 200 -and $响应.ContentLength -gt 0) } finally { $响应.Close() }
				} catch {
					$网络异常 = $_.Exception.GetBaseException()
					if ($网络异常 -is [Net.WebException] -and $null -ne $网络异常.Response) {
						$状态码 = [int]$网络异常.Response.StatusCode
						$网络异常.Response.Close()
						if ($状态码 -eq 410) {
							Write-Output ('警告：[本地供给-{0}] 本地 ZIP 自动修复失败，本路供给已停止。' -f $产物)
							return
						}
					}
					Start-Sleep -Seconds 1
				}
			}
			if ($就绪 -and -not (Test-Path -LiteralPath (Join-Path $目录 $取消标记))) {
				$阶段 = 'HTTP 下载'
				try {
					通过HTTP断点续传下载 -下载地址 $探测地址 -目标路径 $在途路径 -端标注 ('[远端转发-{0}]' -f $产物) -最大重试次数 5 -结构化进度 $true
					$阶段 = '在途文件检查'
					if (-not (Test-Path -LiteralPath $在途路径)) { throw '供给包未落盘' }
					$阶段 = '改名发布'
					Move-Item -LiteralPath $在途路径 -Destination $成品路径 -Force -ErrorAction Stop
					$阶段 = '写完成标记'
					New-Item -ItemType File -Force $标记名 | Out-Null
					$阶段 = '读取成品信息'
					Write-Output ('[远端转发-{0}] 本地供给包拉取完成（{1} 字节）。' -f $产物, (Get-Item -LiteralPath $成品路径).Length)
				} catch {
					$异常文本 = $_.Exception.ToString() -replace '\s+', ' '
					Write-Output ('[远端转发-{0}] 供给阶段失败（{1}）：目录=[{2}] 成品=[{3}] 在途=[{4}] 标记=[{5}] 异常={6}' -f $产物, $阶段, $目录, $成品路径, $在途路径, $标记名, $异常文本)
					Remove-Item -LiteralPath $在途路径 -Force -ErrorAction SilentlyContinue
					if ($_.Exception -is [System.NotSupportedException] -or $_.Exception -is [System.ArgumentException]) { return }
				}
			}
		} -ArgumentList $下载函数文本, $供给地址, $产物名, $供给包名, $本地完成标记, $本地取消标记, (Split-Path -Parent $本地包路径)
	}
	if ($仅启动) {
		return [pscustomobject]@{ 产物名 = $产物名; 下载作业 = $下载作业; 供给作业 = $供给作业; 远程包路径 = $远程包路径; 远程完成标记 = $远程完成标记; 本地包路径 = $本地包路径; 本地完成标记 = $本地完成标记; 本地取消标记 = $本地取消标记 }
	}

	$获胜方 = $null
	while ($true) {
		if (Test-Path -LiteralPath $远程完成标记) { $获胜方 = '远程自下载'; break }
		if (Test-Path -LiteralPath $本地完成标记) { $获胜方 = '本地供给'; break }
		# 流式转发后台作业的输出：行内已自带 [远程自下载-产物名] 端标注（在作业里统一打），此处原样转发不叠加前缀
		# 远端进度只由下载器的「远程下载进度」行负责，监控循环不再重复报同一字节
		Receive-Job -Job $下载作业 | ForEach-Object { Write-Host ('{0}' -f $_) }
		Start-Sleep -Seconds 1
	}

	# 胜负已定：写该产物的取消标记让本地供给任务停止该产物的后续动作，并终止远程后台下载
	New-Item -ItemType File -Force $本地取消标记 | Out-Null
	Stop-Job -Job $下载作业 -ErrorAction SilentlyContinue
	Receive-Job -Job $下载作业 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host ('{0}' -f $_) }
	Remove-Job -Job $下载作业 -Force -ErrorAction SilentlyContinue

	$获胜包路径 = if ($获胜方 -eq '本地供给') { $本地包路径 } else { $远程包路径 }
	Write-Host ('竞速决出：{0} 由{1}获胜（用包 {2}）。' -f $产物名, $获胜方, (Split-Path $获胜包路径 -Leaf))
	if (-not (Test-Path -LiteralPath $获胜包路径)) {
		throw ('竞速决出的包不存在: {0}' -f $获胜包路径)
	}

	return [pscustomobject]@{ 获胜方 = $获胜方; 获胜包路径 = $获胜包路径 }
}

function 竞速-全部产物 {
	param(
		[hashtable]$CLI参数,
		[hashtable]$服务端参数
	)

	# CLI 与服务端同时启动并统一监控；本函数只发送快照，preconnect 的单一汇报器按活跃产物投票并输出四条进度。
	$项表 = @{}
	$状态表 = @{}
	$结果表 = @{ CLI = $null; 服务端 = $null }
	$起始时刻 = Get-Date
	foreach ($产物名 in @('CLI', '服务端')) {
		$参数 = if ($产物名 -eq 'CLI') { $CLI参数 } else { $服务端参数 }
		if ($null -eq $参数) { continue }
		$项 = 竞速-单个产物 @参数 -仅启动
		$项表[$产物名] = $项
		$状态表[$产物名] = @{ 已下载 = 0L; 总长度 = 0L; 本地已下载 = 0L; 本地总长度 = 0L; 已完成 = $false; 已收进度 = $false }
		if ($null -eq $项.PSObject.Properties['下载作业']) {
			$状态表[$产物名].已完成 = $true
			$结果表[$产物名] = $项.获胜包路径
		}
	}
	try {
		while ($true) {
			foreach ($产物名 in @($项表.Keys)) {
				$项 = $项表[$产物名]
				if ($状态表[$产物名].已完成) { continue }
				if ($null -ne $项.供给作业) {
					foreach ($供给输出 in @(Receive-Job -Job $项.供给作业 -ErrorAction SilentlyContinue)) {
						$供给行 = [string]$供给输出
						if ($供给行.StartsWith('__VSI_PROGRESS__')) {
							try { $供给进度 = $供给行.Substring(16) | ConvertFrom-Json; $状态表[$产物名].本地已下载 = [long]$供给进度.已下载; $状态表[$产物名].本地总长度 = [long]$供给进度.总长度 } catch { }
						} elseif (-not [string]::IsNullOrWhiteSpace($供给行)) { Write-Host ($供给行 -replace '^\[本地供给-', '[远端转发-') }
					}
				}
				foreach ($输出项 in @(Receive-Job -Job $项.下载作业 -ErrorAction SilentlyContinue)) {
					$行 = [string]$输出项
					if ($行.StartsWith('__VSI_PROGRESS__')) {
						try {
							$进度 = $行.Substring(16) | ConvertFrom-Json
							$状态表[$产物名].已下载 = [long]$进度.已下载
							$状态表[$产物名].总长度 = [long]$进度.总长度
							$状态表[$产物名].已收进度 = $true
						} catch { }
					} elseif ($行.StartsWith('__VSI_EVENT__')) {
						Write-Output $行
					} elseif (-not [string]::IsNullOrWhiteSpace($行)) {
						Write-Host $行
					}
				}
				$获胜方 = $null
				$远程包被拒绝 = $false
				$结束状态 = @('Completed', 'Failed', 'Stopped')
				$双方已结束 = $项.下载作业.State -in $结束状态 -and ($null -eq $项.供给作业 -or $项.供给作业.State -in $结束状态)
				if (Test-Path -LiteralPath $项.远程完成标记) {
					Write-Host ('__VSI_SNAPSHOT__' + (@{ 端 = '远程'; 产物 = $产物名; 完成 = $true } | ConvertTo-Json -Compress))
					if (确认-竞速压缩包 $项.远程包路径 $产物名 '远程自下载') { $获胜方 = '远程自下载' }
					else {
						Remove-Item -LiteralPath $项.远程完成标记 -Force -ErrorAction SilentlyContinue
						$远程包被拒绝 = $true
					}
				}
				if ($null -eq $获胜方 -and (Test-Path -LiteralPath $项.本地完成标记)) {
					if (确认-竞速压缩包 $项.本地包路径 $产物名 '本地供给') { $获胜方 = '本地供给' }
					else { Remove-Item -LiteralPath $项.本地完成标记 -Force -ErrorAction SilentlyContinue }
				}
				if ($null -eq $获胜方 -and $双方已结束) {
					throw ('警告：{0}安装包不可用，远程下载和本地供给均未交付通过校验的 ZIP，已停止安装。' -f $产物名)
				}
				if ($远程包被拒绝 -and $null -eq $获胜方 -and $null -ne $项.供给作业 -and $项.供给作业.State -notin $结束状态) {
					Write-Host ('[{0}] 保留本地供给，等待可用的替代包。' -f $产物名)
				}
				if ($null -ne $获胜方) {
					New-Item -ItemType File -Force $项.本地取消标记 | Out-Null
					Stop-Job -Job $项.下载作业 -ErrorAction SilentlyContinue
					if ($null -ne $项.供给作业) {
						Stop-Job -Job $项.供给作业 -ErrorAction SilentlyContinue
						Receive-Job -Job $项.供给作业 -ErrorAction SilentlyContinue | Where-Object { -not ([string]$_).StartsWith('__VSI_PROGRESS__') } | ForEach-Object { Write-Host ([string]$_) }
					}
					Receive-Job -Job $项.下载作业 -ErrorAction SilentlyContinue | Where-Object { -not ([string]$_).StartsWith('__VSI_PROGRESS__') } | ForEach-Object {
						$剩余行 = [string]$_
						if ($剩余行.StartsWith('__VSI_EVENT__')) { Write-Output $剩余行 } else { Write-Host $剩余行 }
					}
					Remove-Job -Job $项.下载作业 -Force -ErrorAction SilentlyContinue
					if ($null -ne $项.供给作业) { Remove-Job -Job $项.供给作业 -Force -ErrorAction SilentlyContinue }
					$获胜包路径 = if ($获胜方 -eq '本地供给') { $项.本地包路径 } else { $项.远程包路径 }
					if (-not (Test-Path -LiteralPath $获胜包路径)) { throw ('竞速决出的包不存在: {0}' -f $获胜包路径) }
					$结果表[$产物名] = $获胜包路径
					$状态表[$产物名].已完成 = $true
					Write-Host ('竞速决出：{0} 由{1}获胜（用包 {2}）。' -f $产物名, $获胜方, (Split-Path $获胜包路径 -Leaf))
				}
			}
			if (@($项表.Keys | Where-Object { -not $状态表[$_].已完成 }).Count -eq 0) { break }
			foreach ($产物名 in @('CLI', '服务端')) {
				if (-not $项表.ContainsKey($产物名) -or $状态表[$产物名].已完成) { continue }
				# 下载作业首份真实进度之前不发快照：默认零值会被主流程标成「已就绪」而打印「已传 0 字节」（与本地协调器同一道门）。
				if ($状态表[$产物名].已收进度 -and $项表[$产物名].下载作业.State -notin @('Completed', 'Failed', 'Stopped')) {
					Write-Host ('__VSI_SNAPSHOT__' + (@{ 端 = '远程'; 产物 = $产物名; 已下载 = [long]$状态表[$产物名].已下载; 总长度 = [long]$状态表[$产物名].总长度 } | ConvertTo-Json -Compress))
				}
				if ($状态表[$产物名].本地总长度 -gt 0 -and $项表[$产物名].供给作业.State -notin @('Completed', 'Failed', 'Stopped')) { Write-Host ('__VSI_SNAPSHOT__' + (@{ 端 = '本地'; 产物 = $产物名; 已下载 = [long]$状态表[$产物名].本地已下载; 总长度 = [long]$状态表[$产物名].本地总长度 } | ConvertTo-Json -Compress)) }
			}
			Start-Sleep -Seconds 1
		}
	} finally {
		foreach ($项 in @($项表.Values)) {
			if ($null -ne $项.PSObject.Properties['下载作业']) { Remove-Job -Job $项.下载作业 -Force -ErrorAction SilentlyContinue }
			if ($null -ne $项.PSObject.Properties['供给作业'] -and $null -ne $项.供给作业) { Remove-Job -Job $项.供给作业 -Force -ErrorAction SilentlyContinue }
		}
	}
	return $结果表
}

function 清理-竞速暂存目录 {
	param(
		[string]$暂存目录
	)

	# 竞速暂存目录的清理规则（并发安全）：**绝不整目录删除**——另一窗口/另一条连接（同一主机、同一提交号，暂存目录名也相同）可能正在往本目录上传在途文件，整删会把它的 <包名>.uploading 连目录一起清走，它的改名命令随即报「在途文件不在」并放弃本地供给（实测已发生：远端 race-<提交号> 目录整个消失，本地供给只拿到退出码 1，真因还被 CLIXML 噪声淹没）。
	# 必清的只有「会让本轮误判」的东西：完成/取消标记（残留标记 = 假获胜）与已完成产物包（本轮要重新竞速）；
	# 在途文件按名型与年龄判归属：6 小时内还在动 = 活连接的文件，一概不碰；更旧 = 死连接遗留，顺手清掉免得堆积。
	# .uploading = 本地供给正在往远端传的那一份；.downloading-<PID> = 远端自下载的私有在途名（可能被下一个会话认领续传，能省一轮 190MB 下载）
	if ([string]::IsNullOrWhiteSpace($暂存目录)) { return }
	if (-not (Test-Path -LiteralPath $暂存目录)) {
		New-Item -ItemType Directory -Force -Path $暂存目录 | Out-Null
		return
	}
	$在途保留下限 = (Get-Date).AddHours(-6)
	foreach ($项 in @(Get-ChildItem -LiteralPath $暂存目录 -Force -ErrorAction SilentlyContinue)) {
		if (($项.Name -like '*.uploading' -or $项.Name -like '*.downloading-*') -and $项.LastWriteTime -gt $在途保留下限) { continue }
		Remove-Item -LiteralPath $项.FullName -Recurse -Force -ErrorAction SilentlyContinue
	}
}

function 取-下载地址 {
	param(
		[string]$通道,
		[string]$版本提交号,
		[string]$架构
	)

	$文件名 = 'vscode-server-{0}.zip' -f $架构
	return 'https://vscode.download.prss.microsoft.com/dbazure/download/{0}/{1}/{2}' -f $通道, $版本提交号, $文件名
}

function 停止-占用安装目录的进程 {
	param(
		[string]$安装目录,
		[string]$版本提交号
	)

	$进程列表 = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
		($_.ExecutablePath -and $_.ExecutablePath.StartsWith($安装目录, [System.StringComparison]::OrdinalIgnoreCase)) -or
		($_.CommandLine -and $_.CommandLine -like ('*' + $版本提交号 + '*'))
	}

	foreach ($进程 in $进程列表) {
		try {
			Stop-Process -Id $进程.ProcessId -Force -ErrorAction SilentlyContinue
		} catch {
		}
	}
}

function 清理-历史版本服务端 {
	param(
		[string]$版本提交号
	)

	# 历史版本回收：客户端只认自己提交号的 server，更新后的客户端不会回头调用旧版本，旧版本留着只吃磁盘（每套约 250MB）。
	# 保留三类：本次提交号的版本、有进程正在使用的版本（命令行含该版本提交号，可能是活会话或保活 daemon）、按目录修改时间最新的 5 个（多台机器/回滚场景的缓冲，与官方启动入口 GC 的保留量一致）；其余一律删除。
	# 目录修改时间当作最后使用时间，每次连接把当前版本目录刷新为此刻；Stable 与 Insiders 两棵数据目录同规则各清各的。
	$全部命令行 = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | ForEach-Object { $_.CommandLine })
	foreach ($数据目录 in @((Join-Path $HOME '.vscode-server'), (Join-Path $HOME '.vscode-server-insiders'))) {
		if (-not (Test-Path -LiteralPath $数据目录)) { continue }
		$候选 = @()
		foreach ($根 in @((Join-Path $数据目录 'cli\servers'), (Join-Path $数据目录 'bin'))) {
			if (-not (Test-Path -LiteralPath $根)) { continue }
			$候选 += @(Get-ChildItem -LiteralPath $根 -Directory -ErrorAction SilentlyContinue)
		}
		$名次 = 0
		foreach ($版本目录 in @($候选 | Sort-Object LastWriteTime -Descending)) {
			$版本提交号段 = if ($版本目录.Name -match '^[0-9a-fA-F]{40}$') { $版本目录.Name } else { ($版本目录.Name -split '-', 2)[-1] }
			if ($版本提交号段 -notmatch '^[0-9a-fA-F]{40}$') { continue }
			if ($版本提交号段 -eq $版本提交号) {
				$版本目录.LastWriteTime = Get-Date
				continue
			}
			$在用 = $false
			foreach ($命令行 in $全部命令行) {
				if ($命令行 -and $命令行.Contains($版本提交号段)) { $在用 = $true; break }
			}
			if ($在用) { continue }
			$名次++
			if ($名次 -le 5) { continue }
			Remove-Item -LiteralPath $版本目录.FullName -Recurse -Force -ErrorAction SilentlyContinue
			if (-not (Test-Path -LiteralPath $版本目录.FullName)) {
				# 走成功流而非 Write-Host：本函数现由后台进程执行，输出经 -RedirectStandardOutput 落进报告文件，下一轮开头回放
				Write-Output ('已清理历史版本服务端: {0}' -f $版本目录.Name)
			}
		}
	}
}

function 启动-后台历史清理 {
	param(
		[string]$版本提交号,
		[string]$报告路径
	)

	# 删除每个约 250MB 的旧版本目录实测要数秒，十几个版本能把连接前流程占住近一分钟（实测 12:54:10~12:55:03 全在做清理），而历史清理与本次安装毫无先后依赖，故改由脱离本会话的后台 powershell 执行。
	# 报告行经 -RedirectStandardOutput 落进报告文件（.NET 进程重定向以 FileShare.Read 建文件，主流程与下一轮都能共享读），末尾附完成标记供回放判定。
	# Start-Process 起的进程不随本会话退出而死（Windows 无父死连坐）；本脚本的僵尸会话清理只杀启动超过 5 分钟且祖先链无 sshd 的 powershell，本进程寿命远不到 5 分钟且父链含存活 sshd，不沾。
	# 代价：不再保证“清理先于下载腾出磁盘”，磁盘吃紧的主机上删除与下载会并发。
	$清理脚本 = 'function 清理-历史版本服务端 { ' + (Get-Command '清理-历史版本服务端').Definition + " }`r`n" + ("清理-历史版本服务端 -版本提交号 '{0}'`r`n" -f $版本提交号) + ("Write-Output '{0}'" -f $script:历史清理完成标记)
	$报告目录 = Split-Path -Parent $报告路径
	if (-not [string]::IsNullOrWhiteSpace($报告目录) -and -not (Test-Path -LiteralPath $报告目录)) {
		New-Item -ItemType Directory -Force -Path $报告目录 | Out-Null
	}
	$编码 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($清理脚本))
	$powershell路径 = (Get-Process -Id $PID).Path
	if ([string]::IsNullOrWhiteSpace($powershell路径)) { $powershell路径 = 'powershell.exe' }
	try {
		$null = Start-Process -FilePath $powershell路径 -ArgumentList @('-NoProfile', '-NonInteractive', '-EncodedCommand', $编码) -WindowStyle Hidden -RedirectStandardOutput $报告路径 -RedirectStandardError ($报告路径 + '.err') -PassThru
		Write-Output ('历史版本清理已在远端后台启动（不占用本次安装流程），清理明细在下一次连接开头回放。')
	} catch {
		# 起不了后台进程（主机策略限制等）时退化为本轮同步清理，磁盘卫生不因改造而丢失
		Write-Output ('后台历史清理启动失败（{0}），本轮改为同步清理。' -f $_.Exception.Message)
		清理-历史版本服务端 -版本提交号 $版本提交号
	}
}

function 回放-历史清理报告 {
	param(
		[string]$报告路径
	)

	# 后台清理的输出不在本轮会话里，这里把上一轮报告原样回放（读文件不阻塞）。完成标记齐备 = 回放后删除；报告新鲜但无标记 = 上一轮仍在跑，本轮不重复启动（避免两个进程同写一份报告、互相抢删）；报告超龄仍无标记 = 上一轮进程已随断线/重启消失，删掉重开
	# 返回 $true 表示报告文件仍在（本轮不必再起后台清理）
	if (-not (Test-Path -LiteralPath $报告路径)) { return $false }
	if ((Get-Item -LiteralPath $报告路径).LastWriteTime -lt (Get-Date).AddMinutes(-30)) {
		Write-Output ('后台历史清理报告超过 30 分钟仍未完成（进程可能已随断线消失），本轮重新启动。')
		Remove-Item -LiteralPath $报告路径 -Force -ErrorAction SilentlyContinue
		Remove-Item -LiteralPath ($报告路径 + '.err') -Force -ErrorAction SilentlyContinue
		return $false
	}
	$行 = @()
	try {
		$行 = @(Get-Content -LiteralPath $报告路径 -ErrorAction Stop | Where-Object { $_ -ne '' })
	} catch {
		return $true
	}
	if ($行 -notcontains $script:历史清理完成标记) { return $true }
	foreach ($一行 in $行) {
		if ($一行 -ne $script:历史清理完成标记) { Write-Output ('[上一轮后台历史清理] {0}' -f $一行) }
	}
	Remove-Item -LiteralPath $报告路径 -Force -ErrorAction SilentlyContinue
	Remove-Item -LiteralPath ($报告路径 + '.err') -Force -ErrorAction SilentlyContinue
	return $false
}

function 通过HTTP断点续传下载 {
	param(
		[string]$下载地址,
		[string]$目标路径,
		[string]$端标注 = '[远程自下载-服务端]',
		[bool]$结构化进度 = $false,
		[int]$最大重试次数 = 0
	)
	# $最大重试次数：0 = 无限重试（官方源下载，断网也要等到恢复）；>0 = 达到上限即抛出（转发供给拉取：监听器已死时快速失败回退官方源，不阻塞安装）

	# 本函数的函数体会被整段文本化送进后台下载作业重新定义（见 $下载函数文本），故自适应函数必须内嵌在函数体内随行，不能依赖外部定义
	# $端标注是本函数每一行输出的强制前缀：本地供给的行由主模块转发时带 [本地供给-产物名]，远端这些行则走单会话 stdout，两端交织在同一份 preconnect 日志里。没有端标注时，“第 1 次下载中断”到底是哪一端的只能靠字节数与前缀有无去猜（2026-10-23 实测：两侧各自的“第 1 次”紧挨着出现、等待秒数还不一样，极易误读成同一件事报了两遍）。
	function 下次汇报间隔($上次汇报间隔, $总计已用秒数, $已下载字节数, $预计总大小) {
		# 自适应报告节奏：判据等价于「预计剩余时间 < 间隔逐级回落到 1 秒所需的总时长 上次汇报间隔*(上次汇报间隔-1)/2」，其中预计剩余时间 = 剩余字节 /（已下载字节数 / 总计已用秒数）；不足即收紧 1 秒、否则放宽 1 秒，切换点随实际速度浮动而非固定 2/3 进度；判据乘开避免除法，已下载 0 字节时恒判放宽，返回值下限 1 秒。
		# 放宽不设上限是刻意设计（判据在预计剩余时间远大于 T(T-1)/2 时持续放宽，间隔渐进趋向 sqrt(2×预计剩余秒数)：中途越慢间隔越长，越接近完成越自动逐级收密到 1 秒）。不得改成固定上限或固定周期（旧写法每 30 秒必刷一行就是那样来的）；进度行本身改由时钟驱动，故间隔再大也不会出现「有字节到却整段无输出」
		if (($预计总大小 - $已下载字节数) * $总计已用秒数 * 2 -lt $上次汇报间隔 * ($上次汇报间隔 - 1) * $已下载字节数) {
			return [Math]::Max(1, $上次汇报间隔 - 1)
		}
		else {
			return $上次汇报间隔 + 1
		}
	}
	function 发送-下载进度([long]$已下载字节数, [long]$总字节数) {
		if ($结构化进度) { Write-Output ('__VSI_PROGRESS__' + (@{ 已下载 = $已下载字节数; 总长度 = $总字节数 } | ConvertTo-Json -Compress)) }
	}
	function 写-进度主机([string]$文本) {
		if (-not $结构化进度) { Write-Host $文本 }
	}
	function 写-竞速事件([string]$文本) {
		# 结构化模式只发送协议事件，不能直接 Write-Host；主流程统一决定这些事件的汇报时点。
		if ($结构化进度) {
			$产物名 = ''
			if ($端标注 -match '^\[远程自下载-(?<产物>[^\]]+)\]$') { $产物名 = $Matches['产物'] }
			Write-Output ('__VSI_EVENT__' + (@{ 端 = '远程'; 产物 = $产物名; 文本 = $文本 } | ConvertTo-Json -Compress))
		} else {
			Write-Host $文本
		}
	}

	# 基于 HTTP Range 头的断点续传：本地已存在部分文件时从偏移处继续。
	# 不限重试次数与总时长；重试时刻对齐到下个汇报周期（见下方单一时钟），所有输出带时间戳。
	# 报告周期在重试循环外初始化：断点续传时继承上一段的周期，不从 1 秒重新开始
	$重试次数 = 0
	$报告周期秒数 = 1
	# 总计已用秒数的计时起点同样在重试循环外：估算平均速度 = 已下载字节数 / 总计已用秒数
	$下载起始时刻 = Get-Date
	# 同一产物一旦从响应确认总长度，就在等待响应头和后续重连中沿用；新响应给出明确长度时再以它为准，不让百分比随连接生命周期时有时无。
	$已知总长度 = 0
	# 单一时钟（汇报周期既是进度行的打印节奏，也是中断行与重试的节奏）：
	# ①下载地址随首次尝试的起始行公布一次，其后每轮不再回显（实测一次截断风暴重试到 50 余轮，同一条链接把日志刷满）；
	# ②上次汇报时刻由进度行与中断行共同推进，故一轮里两类行不会各打一遍——一次中断恒为一条消息，不再有「起始行 + 中断行」两条；
	# ③异常先记录不立即打印，等到下个汇报周期再汇报并立即重试：等待 = 周期 − 本轮在上次汇报之后已耗掉的秒数（下限 1 秒）。一次耗时几十秒的停等本身就算消耗了一个周期，故不会在其上再叠一段固定等待；周期上限不写死（放宽无上限，中途越慢间隔越长）。
	$地址已公布 = $false
	# 上次汇报时刻由进度行与中断行共同推进；必须用现实时刻初始化，绝不能用 [datetime]::MinValue（否则 catch 里算「本轮已耗」时 [int] 转换会抛异常，异常从 catch 逸出会穿透重试循环、整条下载当场中止；实测缺陷已由 _probe\download-log-selftest.ps1 拦下）
	$上次汇报时刻 = Get-Date
	$等待秒数 = 1
	while ($true) {
		$重试次数++
		$已存在字节数 = 0
		# 本轮落地字节数在 try 外先归零：catch 里要靠它判「本轮是否毫无进展」（连接秒失败时 try 内根本没走到赋值）
		$已写入字节数 = 0
		# 本轮放宽至多一次：头阶段 0 字节行与中断行都会放宽周期，一次快速失败的连接尝试若两条都发就计了两次放宽，重试退避翻倍加速（实测 60 秒内中断行从 ~11 条掉到 7 条）；头阶段汇报过则由它承担本轮放宽，中断行不再重复
		$头阶段已汇报 = $false
		if (Test-Path $目标路径) {
			$已存在字节数 = (Get-Item $目标路径).Length
		}
		# 「本次汇报相比上次有无进展」的比对基线：轮起始于磁盘字节数；catch 的「本轮毫无进展」也改与轮起磁盘值比较（重建会把 $已写入字节数 归零，它不再能作轮级证据）
		$轮起磁盘字节数 = $已存在字节数
		$上次汇报字节数 = $已存在字节数

		try {
			# ===== 连接循环：停滞 ⇒ 循环内干净重建（continue）；流正常结束或真实错误才离开循环 =====
			# 停滞判定不写死秒数，与自适应汇报周期同一个时钟：汇报点发现累计字节相比上次汇报毫无增长（整整一个周期没收到一个字节）即判连接停滞，**干净重建 HTTP 连接**续传（Range 从磁盘断点恢复），不按失败处理：不打中断行、不计重试次数、不插额外等待。
			# 停滞**重建事件**也只把周期放宽一档（+1，与无进展汇报同规则）：无上限、无封顶、基于**当时值**——重建只重置计时起点 $上次汇报时刻，周期值原样带过去继续增长，**绝不翻倍也不重置回初值**；持续停滞下窗口按 1,2,3,4,5… 等差增长，慢启动源（实测排队 230 秒才出首字节）的窗口同样终将越过其延迟。任何字节一旦进展，周期即交还 下次汇报间隔 按真实速度收敛（其收紧下限 1 秒是唯一能把周期带回小值的路径，且只发生在真实进展之后）。
			# （重）连后第一次汇报只记基线不判定（新连接还没给过一个窗口）；尚未收到任何字节的慢启动阶段仍按时钟照报 0 字节行，可观测性不变。
			while ($true) {
				$需重建 = $false
				$连接后首报 = $true
				$Web请求 = [System.Net.HttpWebRequest]::Create($下载地址)
				$Web请求.Timeout = 60000
				$Web请求.ReadWriteTimeout = 60000
				if ($已存在字节数 -gt 0) { $Web请求.AddRange($已存在字节数) }
				# 起始行只在首次打一次（含下载地址与续传起点）；其后每轮与每次重建都不再回显
				if (-not $地址已公布) {
					$地址已公布 = $true
					if ($已存在字节数 -gt 0) {
						Write-Host ('{0} 从 {1} 字节处断点续传: {2}' -f $端标注, $已存在字节数, $下载地址)
					} else {
						Write-Host ('{0} 开始下载: {1}' -f $端标注, $下载地址)
					}
				}

				# ===== 响应头阶段同样可观测：同步 GetResponse 期间（DNS/TLS/服务器排队）旧写法整段静默 =====
				# 改 BeginGetResponse + 1 秒切片：到钟点就报一行（总量未知句式，此时已写盘字节只能是断点续传起点，全新下载即 0），首字节迟迟不到日志也不死寂
				$内容总长度 = 0
				$响应流 = $null
				$文件流 = $null
				$响应 = $null
				$响应任务 = $Web请求.BeginGetResponse($null, $null)
				while (-not $响应任务.AsyncWaitHandle.WaitOne(1000)) {
					$当前时间 = Get-Date
					发送-下载进度 $已存在字节数 $已知总长度
					if (($当前时间 - $上次汇报时刻).TotalSeconds -ge $报告周期秒数) {
						$上次汇报时刻 = $当前时间
						$零进展 = ($已存在字节数 -le $上次汇报字节数)
						# 整整一个周期没有新字节 ⇒ 停滞：不再等响应头，干净重建（连后首报只记基线不判定）
						if ((-not $连接后首报) -and $零进展) { $需重建 = $true; break }
						if ($连接后首报) { $连接后首报 = $false }
						$上次汇报字节数 = $已存在字节数
						if ($已知总长度 -gt 0) {
							$进度 = [math]::Round(($已存在字节数 * 100.0) / $已知总长度, 1)
							写-进度主机 ('{0} 远程下载进度：{1} / {2} 字节（{3}%）' -f $端标注, $已存在字节数, $已知总长度, $进度)
						} else {
							写-进度主机 ('{0} 远程下载进度：已传 {1} 字节' -f $端标注, $已存在字节数)
						}
						# 响应头未到无法按本轮响应重新估算，只增不减（无上限）；能走到这里的汇报必是连后首报基线（非基线零进展已走重建，重建处同样 +1）
						$报告周期秒数++
						$头阶段已汇报 = $true
					}
				}
				if ($需重建) {
					try { $Web请求.Abort() } catch { }
					# 停滞重建事件也只放宽一档（+1，与无进展汇报同规则）：无上限、基于当时值，绝不翻倍也不重置回初值——重建只重置计时起点，窗口按 1,2,3,4,5… 等差增长
					$报告周期秒数++
					写-竞速事件 ('{0} 连接持续无新字节，已确认停滞：干净重建 HTTP 连接（续传点 {1} 字节，不算失败）' -f $端标注, $已存在字节数)
					$上次汇报时刻 = Get-Date
					$上次汇报字节数 = $已存在字节数
					continue
				}
				$响应 = $Web请求.EndGetResponse($响应任务)
				$状态码 = [int]$响应.StatusCode
				try {
					if ($状态码 -eq 206) {
						# 服务器支持断点续传：以追加方式写入剩余内容，文件总长度 = 已有部分 + 本次 ContentLength
						$内容总长度 = $已存在字节数 + $响应.ContentLength
						if ($响应.ContentLength -lt 0) { $内容总长度 = 0 }
						$文件流 = [System.IO.File]::Open($目标路径, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write)
					} elseif ($状态码 -eq 200) {
						if ($已存在字节数 -gt 0) {
							Write-Host ('服务器未响应 Range 请求（返回 200），将重新完整下载。')
						}

						$内容总长度 = $响应.ContentLength
						if ($内容总长度 -lt 0) { $内容总长度 = 0 }
						$文件流 = [System.IO.File]::Open($目标路径, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write)
					} else {
						throw ('收到意外的 HTTP 状态码: {0}' -f $状态码)
					}
					if ($内容总长度 -gt 0) { $已知总长度 = $内容总长度 } else { $内容总长度 = $已知总长度 }

					$响应流 = $响应.GetResponseStream()
					$缓冲区 = New-Object byte[] 65536
					# 汇报改为时钟驱动，进度行不再依赖「有字节到达」这个事件：唯一汇报点位于两条路径（本秒拿到了字节 / 本秒一个字节也没拿到）的交汇处，故源端爬行期（连接活着但一个字节都不发）照样按时钟报当前累计字节数——首字节迟迟不到就报 0 字节，日志不会死寂。
					# 旧写法进度行只在 Read 返回的瞬间打印，2026-10-23 实测远端到 update.code.visualstudio.com 首字节前 230 秒零输出，静默被误读成汇报节奏问题；汇报时钟不随数据到达与否变化。
					# 疏密规则：总量已知由 下次汇报间隔 按预计剩余时间自适应，总量未知 +1；零进展（停滞）重建同样 +1；放宽一律不设上限、不翻倍。
					while ($true) {
						$读取结果 = $响应流.BeginRead($缓冲区, 0, $缓冲区.Length, $null, $null)
						# EndRead 必须且只能调一次：拿到字节就结算并退出内层；本秒没拿到只走汇报点，下一轮继续在同一个异步操作上等
						$读取字节数 = -1
						while ($读取字节数 -lt 0) {
							if ($读取结果.AsyncWaitHandle.WaitOne(1000)) {
								$读取字节数 = $响应流.EndRead($读取结果)
							}
							$当前时间 = Get-Date
							发送-下载进度 ($已存在字节数 + $已写入字节数) $内容总长度
							if (($当前时间 - $上次汇报时刻).TotalSeconds -ge $报告周期秒数) {
								$上次汇报时刻 = $当前时间
								$已传总字节数 = $已存在字节数 + $已写入字节数
								$零进展 = ($已传总字节数 -le $上次汇报字节数)
								# 整整一个周期没有新字节 ⇒ 断流：干净重建（连后首报只记基线不判定）
								if ((-not $连接后首报) -and $零进展) { $需重建 = $true; break }
								if ($连接后首报) { $连接后首报 = $false }
								$上次汇报字节数 = $已传总字节数
								# 进度行只有远程/本地两种句式且不带内嵌时间戳：批量补刷后外层显示时刻与实际发生时刻一致，内嵌远端时钟只会与外层本地时钟打架
								if ($内容总长度 -gt 0) {
									$进度 = [math]::Round(($已传总字节数 * 100.0) / $内容总长度, 1)
									写-进度主机 ('{0} 远程下载进度：{1} / {2} 字节（{3}%）' -f $端标注, $已传总字节数, $内容总长度, $进度)
									# 能被汇报出的零进展必是连后首报基线（非基线零进展已走重建）：按总量未知规则放宽一档；有进展由 下次汇报间隔 按预计剩余时间自适应，放宽不设上限
									if ($零进展) { $报告周期秒数++ } else { $报告周期秒数 = 下次汇报间隔 $报告周期秒数 ($当前时间 - $下载起始时刻).TotalSeconds $已传总字节数 $内容总长度 }
								} else {
									写-进度主机 ('{0} 远程下载进度：已传 {1} 字节' -f $端标注, $已传总字节数)
									# 总大小未知（分块响应）时无法估算剩余时间，只增不减（无上限）
									$报告周期秒数++
								}
							}
						}
						if ($需重建) { break }
						if ($读取字节数 -le 0) { break }
						$文件流.Write($缓冲区, 0, $读取字节数)
						$已写入字节数 += $读取字节数
					}
				} finally {
					if ($null -ne $响应流) { $响应流.Dispose(); $响应流 = $null }
					if ($null -ne $文件流) { $文件流.Dispose(); $文件流 = $null }
					if ($null -ne $响应) { $响应.Close(); $响应 = $null }
				}
				if ($需重建) {
					# 停滞前已写盘的字节不丢：续传点从磁盘刷新，下一圈带 Range 续传
					$已存在字节数 = if (Test-Path $目标路径) { (Get-Item $目标路径).Length } else { 0 }
					$已写入字节数 = 0
					# 停滞重建事件也只放宽一档（+1，与无进展汇报同规则）：无上限、基于当时值，绝不翻倍也不重置回初值——重建只重置计时起点，窗口按 1,2,3,4,5… 等差增长
					$报告周期秒数++
					写-竞速事件 ('{0} 连接持续无新字节，已确认停滞：干净重建 HTTP 连接（续传点 {1} 字节，不算失败）' -f $端标注, $已存在字节数)
					$上次汇报时刻 = Get-Date
					$上次汇报字节数 = $已存在字节数
					continue
				}
				break
			}

			if ($内容总长度 -gt 0 -and (Get-Item $目标路径).Length -lt $内容总长度) {
				throw ('下载提前结束: 文件 {0} 字节，预期至少 {1} 字节。' -f (Get-Item $目标路径).Length, $内容总长度)
			}

			# zip 完整性抽检：EOCD 结束记录（PK\x05\x06）必在尾部 64KB 内，缺失即截断包。chunked 响应无 Content-Length 时上面的长度核对被跳过，此为唯一防线。
			# 本函数会以文本形式注入后台作业执行（独立进程），校验逻辑必须内联、不得调用脚本内其他函数
			if ([System.IO.Path]::GetExtension($目标路径) -ieq '.zip') {
				$校验信息 = Get-Item -LiteralPath $目标路径
				$校验尾窗大小 = [int][Math]::Min(65557, $校验信息.Length)
				$校验流 = [System.IO.File]::OpenRead($校验信息.FullName)
				$含EOCD = $false
				try {
					[void]$校验流.Seek($校验信息.Length - $校验尾窗大小, 'Begin')
					$校验尾窗 = New-Object byte[] $校验尾窗大小
					[void]$校验流.Read($校验尾窗, 0, $校验尾窗大小)
					for ($i = 0; $i -le $校验尾窗.Length - 4; $i++) {
						if ($校验尾窗[$i] -eq 0x50 -and $校验尾窗[$i + 1] -eq 0x4B -and $校验尾窗[$i + 2] -eq 0x05 -and $校验尾窗[$i + 3] -eq 0x06) { $含EOCD = $true; break }
					}
				} finally {
					$校验流.Dispose()
				}
				if (-not $含EOCD) {
					throw ('压缩包完整性校验未通过（疑似截断，缺 EOCD）: {0}' -f $目标路径)
				}
			}

			Write-Host ('下载完成。')
			return
		} catch {
			# 416 = 请求区间无效：断点续传起点已不小于服务器完整大小，说明本地文件早已下载完整，视为成功。
			# PS 5.1 中 GetResponse 抛出的 $_.Exception 常是 MethodInvocationException 包装（实测取不到状态码），真正的 WebException 在 InnerException 里，须遍历异常链
			$HTTP状态码 = 0
			$异常 = $_.Exception
			while ($null -ne $异常 -and $HTTP状态码 -eq 0) {
				try { $HTTP状态码 = [int]$异常.Response.StatusCode } catch { }
				$异常 = $异常.InnerException
			}
			# 本地供给尚未发布时监听器返回 404；结构化供给作业本轮立即结束，等待下一次轮询，不产中断行也不消耗重试预算。
			if ($结构化进度 -and $最大重试次数 -gt 0 -and ($HTTP状态码 -eq 404 -or $HTTP状态码 -eq 410)) { return }
			if ($HTTP状态码 -eq 416 -and $已存在字节数 -gt 0) {
				Write-Host ('服务器返回 416：文件 {0} 字节已完整，无需续传。' -f $已存在字节数)
				return
			}
			$中断原因 = $_.Exception.Message
			# 原因来自各处 throw，末尾常自带句号；直接接模板分隔符就拼出「…字节。，下个…」这种错标点。统一剥掉尾部标点与空白后再拼（本模板把原因放最后并以句号收尾，不再让原因夹在中间）
			$中断原因 = $中断原因.TrimEnd('。', '.', '，', ',', '；', ';', '！', ' ', "`r", "`n")
			# 续传点 = 失败瞬间的本地文件长度（本轮已写入的部分已在上面的 finally 里 dispose 落盘），比「本轮起点字节数」更能反映真实进度；停滞不再走这里（连接循环内干净重建），这里只收真实错误（连接被拒/DNS/HTTP 状态码/截断）
			$续传点字节数 = 0
			if (Test-Path $目标路径) { $续传点字节数 = (Get-Item $目标路径).Length }
			$此刻 = Get-Date
			# 本轮一个字节都没落地（连接被拒/DNS 失败等真实错误）：周期放宽一档（无上限），与「总量未知只增不减」同规则；本轮有进度时周期不动——它已由 下次汇报间隔 按真实速度自适应，失败不该额外拖慢恢复。头阶段已汇报过则本轮放宽已由它承担，不二次放宽；判据取磁盘口径（重建会把 $已写入字节数 归零）
			$当前磁盘字节数 = if (Test-Path $目标路径) { (Get-Item $目标路径).Length } else { 0 }
			if (($当前磁盘字节数 -le $轮起磁盘字节数) -and (-not $头阶段已汇报)) { $报告周期秒数++ }
			# 异常不得抢在下个汇报点前打印：先按剩余周期等待，再汇报上个周期发生的中断并立即续传；两行之间不再额外等待，也不内嵌远端时钟。
			$等待秒数 = [Math]::Max(1, [int][Math]::Ceiling($报告周期秒数 - ($此刻 - $上次汇报时刻).TotalSeconds))
			Start-Sleep -Seconds $等待秒数
			$上次汇报时刻 = Get-Date
			写-竞速事件 ('{0} 上个汇报周期内第 {1} 次下载中断（续传点 {2} 字节）：{3}。本次汇报即续传重试' -f $端标注, $重试次数, $续传点字节数, $中断原因)
			if ($最大重试次数 -gt 0 -and $重试次数 -ge $最大重试次数) {
				throw ('{0} 下载失败已达重试上限（{1} 次）：{2}' -f $端标注, $最大重试次数, $中断原因)
			}
		}
	}
}

function 确认-竞速压缩包([string]$路径, [string]$产物名, [string]$来源) {
	try {
			确认-ZIP内容 $路径
			return $true
	} catch {
		Write-Host ('警告：[{0}-{1}] ZIP 内容校验失败，已拒绝此包。{2}' -f $来源, $产物名, $_.Exception.Message)
		return $false
	}
}

function 确认-ZIP内容([string]$路径) {
	if (-not (测试-压缩包完整 $路径)) { throw ('ZIP 文件缺失或归档结构不完整：{0}' -f $路径) }
	$解压工具 = Get-Command tar.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
	if ($null -eq $解压工具) { throw '远端缺少 tar.exe，无法校验 ZIP 内容。' }
	$启动 = New-Object Diagnostics.ProcessStartInfo
	$启动.FileName = $解压工具.Source
	$启动.Arguments = '-xOf "' + (取-Windows扩展路径 $路径) + '"'
	$启动.UseShellExecute = $false
	$启动.CreateNoWindow = $true
	$启动.RedirectStandardOutput = $true
	$启动.RedirectStandardError = $true
	$进程 = [Diagnostics.Process]::Start($启动)
	try {
		$错误任务 = $进程.StandardError.ReadToEndAsync()
		$进程.StandardOutput.BaseStream.CopyTo([IO.Stream]::Null)
		$进程.WaitForExit()
		if ($进程.ExitCode -ne 0) { throw ('{0}：{1}' -f $路径, $错误任务.Result.Trim()) }
	} finally { $进程.Dispose() }
}

function 测试-压缩包完整 {
	param(
		[string]$路径
	)

	# 完整性快检：zip 查头部 PK 魔数与尾部 EOCD 结束记录（PK\x05\x06，必在尾 64KB 内，截断包必缺）。Expand-Archive 对坏包只会报晦涩的 "End of Central Directory record could not be found"，前置校验可给出清晰结论并触发自愈
	if ([string]::IsNullOrWhiteSpace($路径)) { return $false }
	try {
		$流 = [IO.File]::OpenRead((取-Windows扩展路径 $路径))
		try {
			if ($流.Length -lt 22) { return $false }
			$头 = New-Object byte[] 4
			if ($流.Read($头, 0, 4) -ne 4) { return $false }
			if ($头[0] -ne 0x50 -or $头[1] -ne 0x4B) { return $false }
			$尾窗大小 = [int][Math]::Min(65557, $流.Length)
			[void]$流.Seek($流.Length - $尾窗大小, 'Begin')
			$尾窗 = New-Object byte[] $尾窗大小
			[void]$流.Read($尾窗, 0, $尾窗大小)
			for ($i = 0; $i -le $尾窗.Length - 4; $i++) {
				if ($尾窗[$i] -eq 0x50 -and $尾窗[$i + 1] -eq 0x4B -and $尾窗[$i + 2] -eq 0x05 -and $尾窗[$i + 3] -eq 0x06) { return $true }
			}
			return $false
		} finally {
			$流.Dispose()
		}
	} catch {
		return $false
	}
}

function 取-Windows扩展路径([string]$路径) {
	if ($路径.StartsWith('\\?\', [StringComparison]::Ordinal)) { return $路径 }
	$完整路径 = [IO.Path]::GetFullPath($路径)
	if ($完整路径.StartsWith('\\', [StringComparison]::Ordinal)) { return ('\\?\UNC\' + $完整路径.Substring(2)) }
	return ('\\?\' + $完整路径)
}

function 测试-服务端已就绪([string]$目录) {
	$扩展目录 = 取-Windows扩展路径 $目录
	return ([IO.File]::Exists($扩展目录 + '\product.json') -and [IO.Directory]::Exists($扩展目录 + '\bin'))
}

function 取-服务端目录清单([string]$目录) {
	$目录信息 = [IO.DirectoryInfo]::new((取-Windows扩展路径 $目录))
	return ($目录信息.GetFileSystemInfos() | Select-Object Name, Length, Mode | Format-Table -AutoSize | Out-String).TrimEnd()
}

function 展开-服务器压缩包 {
	param(
		[string]$压缩包路径,
		[string]$目标目录
	)

	Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
	确认-ZIP内容 $压缩包路径
	$目标目录 = 取-Windows扩展路径 $目标目录
	$父目录 = [IO.Path]::GetDirectoryName($目标目录)
	$解压目录 = [IO.Path]::Combine($父目录, [IO.Path]::GetRandomFileName())
	$压缩包路径 = 取-Windows扩展路径 $压缩包路径
	$压缩包 = [IO.Compression.ZipFile]::OpenRead($压缩包路径)
	try {
		$条目列表 = @($压缩包.Entries | Where-Object { $_.FullName })
		$包装前缀 = ''
		$首条路径 = $条目列表[0].FullName.Replace('\', '/')
		$分隔位置 = $首条路径.IndexOf('/')
		if ($分隔位置 -gt 0) {
			$候选前缀 = $首条路径.Substring(0, $分隔位置 + 1)
			if (-not ($条目列表 | Where-Object { -not $_.FullName.Replace('\', '/').StartsWith($候选前缀, [StringComparison]::Ordinal) } | Select-Object -First 1)) {
				$包装前缀 = $候选前缀
			}
		}
		[void][IO.Directory]::CreateDirectory($解压目录)
		foreach ($条目 in $条目列表) {
			$相对路径 = $条目.FullName.Replace('\', '/').Substring($包装前缀.Length)
			if ($相对路径 -eq '') { continue }
			$路径片段 = $相对路径.TrimEnd('/') -split '/'
			if ($路径片段 -contains '' -or $路径片段 -contains '.' -or $路径片段 -contains '..' -or $相对路径.Contains(':')) {
				throw ('压缩包包含无效路径：{0}' -f $条目.FullName)
			}
			$落地路径 = $解压目录 + '\' + ($路径片段 -join '\')
			if ($相对路径.EndsWith('/')) {
				[void][IO.Directory]::CreateDirectory($落地路径)
			} else {
				[void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($落地路径))
				[IO.Compression.ZipFileExtensions]::ExtractToFile($条目, $落地路径, $false)
			}
		}
		if (-not (测试-服务端已就绪 $解压目录)) {
			throw '服务端包解压后缺少 product.json 或 bin。'
		}
		if ([IO.Directory]::Exists($目标目录)) { [IO.Directory]::Delete($目标目录) }
		[IO.Directory]::Move($解压目录, $目标目录)
	} finally {
		$压缩包.Dispose()
		try { if ([IO.Directory]::Exists($解压目录)) { [IO.Directory]::Delete($解压目录, $true) } } catch {
			Write-Warning ('清理解压临时目录失败：{0}' -f $_.Exception.Message)
		}
	}

	try { [IO.File]::Delete($压缩包路径) } catch { Write-Warning ('清理服务端压缩包失败：{0}' -f $_.Exception.Message) }
}

$提交号 = '__提交号__'
$发布通道 = '__发布通道__'
# ===== Remote-SSH 管道执行守卫（幂等部署到用户 profile）：远端 sshd 的默认 shell 是 PowerShell 且 Remote-SSH 的连接脚本不带 -NoProfile、经 stdin 管道喂给交互式 REPL 执行，回显与提示符让输出膨胀并滞留在管道渲染段（连接端等不到握手标记只能超时，实测 122 秒超时仍失败）。
# 守卫正文从同目录的兄弟文件读取（引导已把本脚本与守卫文件一起落盘到临时目录，$PSScriptRoot 指向真实路径）
$守卫块 = "`r`n" + [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot 'ssh-pipe-guard.ps1'), [System.Text.Encoding]::UTF8)
$守卫路径 = Join-Path $env:USERPROFILE 'Documents\WindowsPowerShell\profile.ps1'
$守卫现状 = if (Test-Path -LiteralPath $守卫路径) { [System.IO.File]::ReadAllText($守卫路径) } else { '' }
# 版本只以守卫正文为准，升级时不再依赖另一处手写数字保持同步。
$守卫版本 = [regex]::Match($守卫块, '管道执行守卫 v\d+').Value
if ([string]::IsNullOrWhiteSpace($守卫版本)) { throw '管道执行守卫缺少版本标记，拒绝部署。' }
if (-not $守卫现状.Contains($守卫版本 + "'")) {
	# 先剥离旧版守卫块再贴新版：守卫总是追加在文件末尾，从首个守卫特征行截到文件尾即可；旧块若留在前面会先于新版触发并永久卡死（等 EOF 的旧 ReadToEnd）
	$截断位置 = -1
	foreach ($特征 in @('$守卫标记 = ''Remote-SSH 管道执行守卫', '# Remote-SSH 管道执行守卫', '$stdinScriptText', '[Console]::IsInputRedirected')) {
		$位置 = $守卫现状.IndexOf($特征)
		if ($位置 -ge 0 -and ($截断位置 -lt 0 -or $位置 -lt $截断位置)) { $截断位置 = $位置 }
	}
	if ($截断位置 -eq 0) { $守卫现状 = '' }
	elseif ($截断位置 -gt 0) { $守卫现状 = $守卫现状.Substring(0, $截断位置) }
	New-Item -ItemType Directory -Force -Path (Split-Path $守卫路径) | Out-Null
	[System.IO.File]::WriteAllText($守卫路径, ($守卫现状 + $守卫块), (New-Object System.Text.UTF8Encoding($true)))
}

# ===== 僵尸会话自动清理：断线/失败的连接在 Windows 上会留下孤儿 powershell（sshd 会话已死但进程不随死），每个占一个控制台会话，累积后会拖慢新连接的输出投递（实测同一条连接命令，干净时 0.3 秒出首字节、僵尸成堆时 100+ 秒）。判据只看祖先链：向上 12 代找不到 sshd（实际进程名是 sshd.exe，必须用前缀匹配）= 整条会话已死的孤儿；命令行形态不作判据（实测孤儿有三种形态：裸 REPL、sftp 子系统外层壳、命令会话外层壳）；活动连接的会话进程（祖先链里有存活 sshd）与新启动进程（5 分钟内）一概不碰。
$全进程表 = @{}
foreach ($项 in (Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)) {
	$全进程表[[int]$项.ProcessId] = $项
}
$僵尸数 = 0
foreach ($候 in $全进程表.Values) {
	if ($候.Name -ne 'powershell.exe') { continue }
	if (((Get-Date) - $候.CreationDate).TotalMinutes -lt 5) { continue }
	$祖先有sshd = $false
	$游标 = $候
	for ($i = 0; $i -lt 12; $i++) {
		if ($null -eq $游标.ParentProcessId -or $游标.ParentProcessId -eq 0) { break }
		$父 = $全进程表[[int]$游标.ParentProcessId]
		if ($null -eq $父) { break }
		if ($父.Name -like 'sshd*') { $祖先有sshd = $true; break }
		$游标 = $父
	}
	if (-not $祖先有sshd) {
		try { Stop-Process -Id $候.ProcessId -Force -ErrorAction Stop; $僵尸数++ } catch { }
	}
}
if ($僵尸数 -gt 0) {
	Write-Output ('已清理僵尸会话 {0} 个，后续连接的输出投递不再被拖慢。' -f $僵尸数)
}

# ===== 僵尸 sshd 会话清理（上一段够不着的另一半）：客户端早已消失，Windows 的 sshd 会话进程却不自行退出，实测有存活 17.5 小时的（客户端本地早已没有对应 ssh 进程）。它们的 powershell/cmd 后代祖先链里**有** sshd，所以上一段的判据一条也杀不到。
# 判据三全才杀，宁可漏杀不可误杀（杀错一条会当场掐断别人正在用的远程窗口）：
#   ① 树根是 sshd.exe 且命令行带 -R（会话侧进程），其父进程也是 sshd（主监听进程）；
#   ② 整棵树（-R 根、-z 子进程、以及其下 powershell/cmd/conhost 全部后代）当前没有任何 ESTABLISHED 的 TCP 连接；
#   ③ 树龄超过 60 分钟（避开刚建立、连接尚未登记的会话）。
# 必须按整棵树看连接：ESTABLISHED 挂在 -z 子进程名下而非 -R 父进程（实测同一条活会话 -R 0 条、其 -z 1 条），逐进程判会把活会话的 -R 误判成僵尸杀掉。取不到 TCP 连接表（老系统无 Get-NetTCPConnection、权限不足）时整段跳过——没有连接证据就绝不动任何 sshd 会话。
$僵尸会话数 = 0
$连接持有者 = @{}
$能取连接表 = $true
try {
	foreach ($连 in @(Get-NetTCPConnection -State Established -ErrorAction Stop)) {
		$连接持有者[[int]$连.OwningProcess] = $true
	}
} catch { $能取连接表 = $false }
if ($能取连接表) {
	# 本次连接自己的会话树先认出来（本脚本就跑在那条会话里）：树里含 $PID 或含本进程任一祖先，一律跳过
	$自身链 = @{}
	$自身游标 = $全进程表[[int]$PID]
	for ($i = 0; $i -lt 12 -and $null -ne $自身游标; $i++) {
		$自身链[[int]$自身游标.ProcessId] = $true
		$自身游标 = $全进程表[[int]$自身游标.ParentProcessId]
	}
	foreach ($会话根 in $全进程表.Values) {
		if ($会话根.Name -notlike 'sshd*') { continue }
		if ($null -eq $会话根.CommandLine -or ($会话根.CommandLine.IndexOf('-R') -lt 0)) { continue }
		$会话父 = $全进程表[[int]$会话根.ParentProcessId]
		if ($null -eq $会话父 -or $会话父.Name -notlike 'sshd*') { continue }
		# 广度收齐整棵树（层数封顶，防 PID 复用形成环）
		$树 = @([int]$会话根.ProcessId)
		$待扫 = @([int]$会话根.ProcessId)
		for ($层 = 0; $层 -lt 8 -and $待扫.Count -gt 0; $层++) {
			$下一批 = @()
			foreach ($项2 in $全进程表.Values) {
				if ($null -eq $项2.ParentProcessId) { continue }
				if ($待扫 -contains [int]$项2.ParentProcessId) { $树 += [int]$项2.ProcessId; $下一批 += [int]$项2.ProcessId }
			}
			$待扫 = $下一批
		}
		# 自己的会话绝不碰（树里出现 $PID 或自身祖先即跳过；这是最强的一道保险）
		$含自身 = $false
		foreach ($树内 in $树) { if ($自身链[$树内]) { $含自身 = $true; break } }
		if ($含自身) { continue }
		if (((Get-Date) - $会话根.CreationDate).TotalMinutes -lt 60) { continue }
		$树内有连接 = $false
		foreach ($树内 in $树) { if ($连接持有者[$树内]) { $树内有连接 = $true; break } }
		if ($树内有连接) { continue }
		$杀序 = @($树)
		[Array]::Reverse($杀序)
		foreach ($树内 in $杀序) {
			try { Stop-Process -Id $树内 -Force -ErrorAction Stop } catch { }
		}
		$僵尸会话数++
	}
}
if ($僵尸会话数 -gt 0) {
	Write-Output ('已清理僵尸 sshd 会话 {0} 条（客户端早已消失、sshd 不自行退出；有连接的活会话与本次连接的会话一概未碰）。' -f $僵尸会话数)
}

function 清理-未认证SSH残留代理 {
	# 可选的收尾清理：只处理 OpenSSH 的 -y 未认证代理，且必须同时满足无 TCP、无子进程；-R/-z 已认证会话树与所有其他进程绝不触碰。
	$进程快照 = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
	$连接进程 = @{}
	foreach ($连接 in @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue)) { $连接进程[[int]$连接.OwningProcess] = $true }
	$有子进程 = @{}
	foreach ($项 in $进程快照) { if ($null -ne $项.ParentProcessId) { $有子进程[[int]$项.ParentProcessId] = $true } }
	$已清理 = 0
	foreach ($项 in $进程快照) {
		if ($项.Name -ne 'sshd.exe' -or [string]::IsNullOrWhiteSpace($项.CommandLine)) { continue }
		if ($项.CommandLine -notmatch '(^|\s)-y(\s|$)') { continue }
		if ($连接进程.ContainsKey([int]$项.ProcessId) -or $有子进程.ContainsKey([int]$项.ProcessId)) { continue }
		try {
			Stop-Process -Id $项.ProcessId -Force -ErrorAction Stop
			$已清理++
			Write-Output ('已清理未认证 SSH 残留代理 PID {0}（无 TCP、无子进程）。' -f $项.ProcessId)
		} catch {
			Write-Output ('未认证 SSH 残留代理 PID {0} 清理失败：{1}。不影响本次安装结果。' -f $项.ProcessId, $_.Exception.Message)
		}
	}
	Write-Output ('未认证 SSH 残留代理清理完成：共 {0} 个；已认证会话未触碰。' -f $已清理)
}

# -R 转发供给：本地模块已把安装包下载到本地缓存并经回环 HTTP 供给，远端从 $供给地址 拉取（direct-tcpip 转发通道，避开 exec stdin 的关流前≈2MB 写窗口缺陷）。
# 占位符未被替换（仍带 __ 前缀）时视为无供给，全走官方源远程自下载；供给包列表是空格分隔的包名（LOCAL.zip / LOCAL_CLI.zip）。
$供给地址 = '__供给地址__'
$供给包列表文本 = '__供给包列表__'
if ($供给地址.StartsWith('__')) { $供给地址 = '' }
if ($供给包列表文本.StartsWith('__')) { $供给包列表文本 = '' }
$供给包列表 = @($供给包列表文本 -split '\s+' | Where-Object { $_ })

# 竞速暂存目录：本地模块与远程脚本约定在同一目录交换压缩包与标记文件；空串表示未启用竞速，回退远程单独下载
$暂存目录 = '__暂存目录__'
if ($暂存目录 -eq 'AUTO') {
	# 单会话模式的哨兵值：暂存目录由本脚本自行推算，本地模块不探测登录目录、交接改名命令只用 $env:USERPROFILE 基准的相对路径。
	# 必须解析成登录目录基准的绝对路径：相对路径随执行上下文漂移（实测 Start-Job 的 CWD 是「文档」目录，AUTO\REMOTE_CLI.zip 被解析成 文档\AUTO\... 直接报 Cannot find path 中断安装）；帧通道的落盘点恒为登录目录（%USERPROFILE%，见 Windows单会话引导.ps1 的帧接收器），锚定 $env:USERPROFILE 与之对齐。
	$数据目录名 = if ($发布通道 -eq 'insider') { '.vscode-server-insiders' } else { '.vscode-server' }
	$暂存目录 = ('{0}\{1}\race-{2}' -f $env:USERPROFILE, $数据目录名, $提交号)
}
$系统架构 = 取-系统架构标识
$最终安装目录 = 取-安装目录 -通道 $发布通道 -版本提交号 $提交号
# 固定文件名（不含随机后缀），使同一安装目录下的下载路径确定，便于识别与断点续传定位
$下载压缩包路径 = Join-Path (Split-Path -Parent $最终安装目录) 'vscode-server-download.zip'
$下载地址 = 取-下载地址 -通道 $发布通道 -版本提交号 $提交号 -架构 $系统架构
$CLI信息 = 取-CLI安装信息 -通道 $发布通道 -版本提交号 $提交号 -架构 $系统架构

Write-Host ('准备安装 VS Code 远程服务，提交号: {0}' -f $提交号)
Write-Host ('发布通道: {0}' -f $发布通道)
Write-Host ('自动检测到的系统架构: {0}' -f $系统架构)
Write-Host ('自动检测到的安装目录: {0}' -f $最终安装目录)

# ===== 历史版本回收：后台进程执行，不占用本次连接的主流程 =====
$历史清理报告路径 = Join-Path (Join-Path $HOME $(if ($发布通道 -eq 'insider') { '.vscode-server-insiders' } else { '.vscode-server' })) '.vsi-gc-report.log'
if (-not (回放-历史清理报告 -报告路径 $历史清理报告路径)) {
	启动-后台历史清理 -版本提交号 $提交号 -报告路径 $历史清理报告路径
}

# ===== 判定待装产物：已就位的产物不参与竞速，避免无谓的下载与上传 =====
$CLI已就位 = Test-Path -LiteralPath $CLI信息.落地路径
# Remote-SSH 的 CLI 用 server 目录下的 product.json 与 bin 判定安装完整性
$服务端已就绪 = 测试-服务端已就绪 $最终安装目录

$启用竞速 = -not [string]::IsNullOrWhiteSpace($暂存目录)
$CLI获胜包路径 = $null
$获胜包路径 = $下载压缩包路径
if ($启用竞速) {
	# ===== 竞速模式：每个缺失产物各竞速一次（本地下载+上传 vs 远程自下载，先完成者获胜），CLI 与服务端独立判胜、互不拖累 =====
	# 单边断网时由另一边补上：远端连不上下载服务器就等本地供给，本地下载失败就等远程自下载
		# 清建暂存目录：只清会让本轮误判的标记与残留完成包，**绝不整删目录**（并发连接的在途上传会被毁掉，详见 清理-竞速暂存目录）
		清理-竞速暂存目录 -暂存目录 $暂存目录
	# -R 转发供给与官方源自下载同时启动：供给作业等待本地包就绪后拉取，官方源作业立即开始，完成标记先到者获胜。
	# 供给触发标记：Linux 帧路径的本地供给听到此行才启动（Windows -R 路径供给已在连接前启动，回调忽略此标记）；只报仍需竞速的产物。
	$待装产物名 = @()
	if (-not $CLI已就位) { $待装产物名 += 'CLI' }
	if (-not $服务端已就绪) { $待装产物名 += '服务端' }
	if ($待装产物名.Count -gt 0) {
		Write-Host ('__接管预备完成__{0}' -f ($待装产物名 -join ' '))
	}
	# 把断点续传下载函数以文本形式带入后台作业（Start-Job 是独立进程，无法直接调用本脚本函数），两个产物同时开始、由一个汇报器统一输出。
	$下载函数文本 = (Get-Command '通过HTTP断点续传下载').Definition
	$CLI参数 = $null
	$服务端参数 = $null
	if (-not $CLI已就位) {
		$CLI参数 = @{ 产物名 = 'CLI'; 下载地址 = $CLI信息.下载地址; 远程包路径 = (Join-Path $暂存目录 'REMOTE_CLI.zip'); 远程完成标记 = (Join-Path $暂存目录 'REMOTE_CLI_DONE'); 本地包路径 = (Join-Path $暂存目录 'LOCAL_CLI.zip'); 本地完成标记 = (Join-Path $暂存目录 ('LOCAL_CLI_DONE.{0}' -f $系统架构)); 本地取消标记 = (Join-Path $暂存目录 'LOCAL_CLI_CANCEL'); 下载函数文本 = $下载函数文本; 供给地址 = $供给地址; 供给包名 = 'LOCAL_CLI.zip' }
	}
	if (-not $服务端已就绪) {
		$服务端参数 = @{ 产物名 = '服务端'; 下载地址 = $下载地址; 远程包路径 = (Join-Path $暂存目录 'REMOTE.zip'); 远程完成标记 = (Join-Path $暂存目录 'REMOTE_DONE'); 本地包路径 = (Join-Path $暂存目录 'LOCAL.zip'); 本地完成标记 = (Join-Path $暂存目录 ('LOCAL_DONE.{0}' -f $系统架构)); 本地取消标记 = (Join-Path $暂存目录 'LOCAL_CANCEL'); 下载函数文本 = $下载函数文本; 供给地址 = $供给地址; 供给包名 = 'LOCAL.zip' }
	}
	$全部竞速结果 = 竞速-全部产物 -CLI参数 $CLI参数 -服务端参数 $服务端参数
	$CLI获胜包路径 = $全部竞速结果.CLI
	$获胜包路径 = $全部竞速结果.服务端
	if ($待装产物名.Count -gt 0) {
		# 至少一个产物竞速决出：该行触发主流程立即击杀本地供给进程树（零轮询即时取消）
		Write-Host '竞速获胜：全部产物已就位，开始安装。'
	}
	else {
		# CLI 与服务端均已就位时根本没发生竞速与下载，如实说明，避免"竞速获胜/下载地址"被误读成每次连接都在重新下载
		Write-Host 'CLI 与服务端均已就位：本轮零下载，跳过竞速，直接进入安装检查。'
	}
}

# ===== 安装 CLI 与 Server 的共享目录变更串行化：下载竞速已在锁外完成；锁只覆盖 CLI 落位、Server 清理/解压，避免同提交号的并发连接互删目录。锁文件放在稳定数据目录，安装目录清理不会删除锁。=====
$安装锁目录 = Join-Path (Join-Path $HOME $(if ($发布通道 -eq 'insider') { '.vscode-server-insiders' } else { '.vscode-server' })) 'install-locks'
New-Item -ItemType Directory -Force -Path $安装锁目录 | Out-Null
$安装锁路径 = Join-Path $安装锁目录 ('.vsi-install-{0}.lock' -f $提交号)
$安装锁流 = $null
$安装锁起始 = Get-Date
Write-Host ('等待同提交号安装锁：{0}' -f $提交号)
while ($null -eq $安装锁流) {
	try { $安装锁流 = [System.IO.File]::Open($安装锁路径, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None) }
	catch [System.IO.IOException] {
		if (((Get-Date) - $安装锁起始).TotalMinutes -ge 30) { throw ('等待同提交号安装锁超过 30 分钟：{0}' -f $安装锁路径) }
		Start-Sleep -Seconds 1
	}
}
try {
	Write-Host ('已取得同提交号安装锁（等待 {0:N1} 秒）。' -f ((Get-Date) - $安装锁起始).TotalSeconds)
	$CLI已就位 = Test-Path -LiteralPath $CLI信息.落地路径
	$服务端已就绪 = 测试-服务端已就绪 $最终安装目录
	if ($服务端已就绪) {
		Write-Host ('同提交号的 Server 已由并行安装会话完整安装，跳过清理与解压: {0}' -f $最终安装目录)
		$目录表格 = 取-服务端目录清单 $最终安装目录
		Write-Host $目录表格
		if ('__清理未认证连接__' -eq '1') { 清理-未认证SSH残留代理 }
		return
	}
	if ($CLI已就位 -and $null -ne $CLI获胜包路径) {
		Write-Host ('CLI 已由并行安装会话就位，跳过重复安装: {0}' -f $CLI信息.落地路径)
		$CLI获胜包路径 = $null
	}
	if ($CLI已就位) {
		Write-Host ('CLI 已存在，跳过安装: {0}' -f $CLI信息.落地路径)
	} elseif (($null -ne $CLI获胜包路径) -and (测试-压缩包完整 $CLI获胜包路径)) {
		安装-CLI压缩包 -压缩包路径 $CLI获胜包路径 -CLI信息 $CLI信息
	} else {
		if ($null -ne $CLI获胜包路径) {
			Write-Host ('警告: 竞速决出的 CLI 包不完整（疑似截断），弃用并改由远程下载: {0}' -f $CLI获胜包路径)
			Remove-Item -LiteralPath $CLI获胜包路径 -Force -ErrorAction SilentlyContinue
		}
		安装-远程CLI -CLI信息 $CLI信息
	}
	if ($服务端已就绪) {
		Write-Host ('同提交号的 Server 已完整安装，跳过下载与解压: {0}' -f $最终安装目录)
		$目录表格 = 取-服务端目录清单 $最终安装目录
		Write-Host $目录表格
		if ('__清理未认证连接__' -eq '1') { 清理-未认证SSH残留代理 }
		return
	}
	停止-占用安装目录的进程 -安装目录 $最终安装目录 -版本提交号 $提交号
	$扩展安装目录 = 取-Windows扩展路径 $最终安装目录
	if ([IO.Directory]::Exists($扩展安装目录)) { [IO.Directory]::Delete($扩展安装目录, $true) }
	[void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($扩展安装目录))
	if (-not $启用竞速) {
		Write-Host '开始通过 HTTP 断点续传下载压缩包。'
		通过HTTP断点续传下载 -下载地址 $下载地址 -目标路径 $下载压缩包路径
	}
	$候选包列表 = @($获胜包路径)
	if ($启用竞速) { $候选包列表 += (Join-Path $暂存目录 'LOCAL.zip'); $候选包列表 += (Join-Path $暂存目录 'REMOTE.zip') }
	$候选包列表 += $下载压缩包路径
	$可用包路径 = ''
	foreach ($候选包 in ($候选包列表 | Select-Object -Unique)) {
		if ([string]::IsNullOrWhiteSpace($候选包)) { continue }
		$扩展包路径 = 取-Windows扩展路径 $候选包
		if (-not [IO.File]::Exists($扩展包路径)) { continue }
		if (测试-压缩包完整 $候选包) { $可用包路径 = $候选包; break }
		Write-Host ('警告: 压缩包不完整（疑似截断），弃用: {0}' -f $候选包)
		[IO.File]::Delete($扩展包路径)
	}
	if ($可用包路径 -eq '') {
		Write-Host '所有候选压缩包均不可用，前台重新下载。'
		Remove-Item -LiteralPath $下载压缩包路径 -Force -ErrorAction SilentlyContinue
		通过HTTP断点续传下载 -下载地址 $下载地址 -目标路径 $下载压缩包路径
		if (测试-压缩包完整 $下载压缩包路径) { $可用包路径 = $下载压缩包路径 } else { throw ('重新下载的压缩包仍不完整: {0}' -f $下载压缩包路径) }
	}
	Write-Host '下载完成，开始解压。'
	展开-服务器压缩包 -压缩包路径 $可用包路径 -目标目录 $最终安装目录
	if (-not [string]::IsNullOrWhiteSpace($暂存目录)) { 清理-竞速暂存目录 -暂存目录 $暂存目录 }
	Write-Host '安装完成，当前目录内容如下。'
	$目录表格 = 取-服务端目录清单 $最终安装目录
	Write-Host $目录表格
	if ('__清理未认证连接__' -eq '1') { 清理-未认证SSH残留代理 }
} finally {
	if ($null -ne $安装锁流) { $安装锁流.Dispose() }
}
