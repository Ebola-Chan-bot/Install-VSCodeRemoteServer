[CmdletBinding()]
param(
	[Parameter(Mandatory = $true, Position = 0)]
	[string]$远程主机,
	[Parameter(Mandatory = $true)]
	[ValidateSet('预览版', '稳定版')]
	[string]$本地版本,
	[switch]$仅服务保活,
	[switch]$移除服务保活,
	[switch]$含服务保活,
	[switch]$清理未认证连接
)

# 仅供 VS Code 扩展的 preconnect 调用：免密、非交互，不再提供命令行模块入口。


# 加载私有远程脚本模板
$script:模块根目录 = $PSScriptRoot
$script:远程脚本_通用 = Get-Content -Path (Join-Path $script:模块根目录 'private\remote-install-common.ps1') -Raw -Encoding UTF8
$script:远程脚本_Linux = Get-Content -Path (Join-Path $script:模块根目录 'private\remote-install-linux.sh') -Raw -Encoding UTF8
$script:脚本_sysroot部署 = Get-Content -Path (Join-Path $script:模块根目录 'private\sysroot-deploy.sh') -Raw -Encoding UTF8
$script:脚本_原生组件补丁 = Get-Content -Path (Join-Path $script:模块根目录 'private\native-patch.sh') -Raw -Encoding UTF8
$script:脚本_服务保活部署 = Get-Content -Path (Join-Path $script:模块根目录 'private\keepalive-deploy.sh') -Raw -Encoding UTF8
$script:脚本_服务保活包装 = Get-Content -Path (Join-Path $script:模块根目录 'private\keepalive-wrapper.sh') -Raw -Encoding UTF8
$script:脚本_服务保活改名器 = (Get-Content -Path (Join-Path $script:模块根目录 'private\keepalive-renamer.js') -Raw -Encoding UTF8) -replace "`r`n", "`n"
# 会话引导与编排的脚本正文一律独立成文件（不在 psm1 里内嵌字符串），sh 正文加载时归一 LF 行尾（sh 对 \r 零容忍）
# stdin 引导是「固定极小」的一层：载荷经标准输入送达、argv 只装本引导的 EncodedCommand，命令行长度与安装脚本大小彻底解耦
$script:脚本_单会话引导 = Get-Content -Path (Join-Path $script:模块根目录 'private\Windows单会话引导.ps1') -Raw -Encoding UTF8
# stdin 引导加载时剔除整行注释与空行（同安装脚本正文的纪律）：注释只服务维护、不占 argv 预算——此前原文编码已占 6400 字符，帧通道改造后的代码体若连注释一起编码会顶穿守卫线
$script:脚本_stdin引导 = ((Get-Content -Path (Join-Path $script:模块根目录 'private\windows-stdin-bootstrap.ps1') -Raw -Encoding UTF8) -split "`r?`n" | Where-Object { $_ -notmatch '^\s*#' -and $_.Trim() -ne '' }) -join "`n"
$script:脚本_会话帧循环 = (Get-Content -Path (Join-Path $script:模块根目录 'private\会话帧循环.sh') -Raw -Encoding UTF8) -replace "`r`n", "`n"
$script:脚本_环境探测命令 = (Get-Content -Path (Join-Path $script:模块根目录 'private\环境探测命令.txt') -Raw -Encoding UTF8) -replace "`r`n", "`n"
$script:脚本_接管编排模板 = (Get-Content -Path (Join-Path $script:模块根目录 'private\接管编排脚本模板.sh') -Raw -Encoding UTF8) -replace "`r`n", "`n"
# 供给子进程日志的实时转发登记：{产物名; 路径; 已读字节; 残段}。子进程 stdout/stderr 重定向到日志文件，这里按字节偏移增量读出立刻上屏，本地下载/上传进度不再积压到收尾统一打印
$script:供给日志登记 = New-Object System.Collections.ArrayList
# 供给线程事件队列（同步列表）：Linux 帧上传器与 Windows HTTP 供给监听器都在独立 runspace 里，其 Write-Host 不可靠，事件经队列交主线程读循环上屏（2026-11-17 B 服务器 207MB 交接无任何动静的排障教训）
$script:帧上传事件队列 = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
# Windows 平台探针顺带上报的待装产物清单（CLI/服务端）：-R 供给路径据此在连接前启动本地供给；探针未报时保守按双产物供给
$script:探测待装产物 = $null

# SSH 密码复用状态（由 初始化-SSH会话 设置）
$script:SSH密码选项 = @()
$script:密码已注入 = $false
# 远端输出中未闭合的 OSC 标题序列跨行跟踪标志（由 剥离-终端控制序列 使用）
$script:标题序列未闭合 = $false

function 剥离-终端控制序列 {
	param(
		[string]$文本
	)

	# 带 -TTY 分配 PTY 后，远端 Windows 控制台（conhost/PowerShell）会向输出流插入 VT 控制序列：清屏 ESC[2J、光标归零 ESC[H、藏/显光标、设窗口标题的 OSC 序列（内部可含换行且可跨行到达）。这些序列原样透传到本地终端会被照做执行，造成提前清屏、光标乱跳、逐字重影、行首大段空白等错位乱行。逐行转发前一律剥掉，只留纯文本。
	$结果 = New-Object System.Text.StringBuilder
	$位置 = 0
	while ($位置 -lt $文本.Length) {
		$字符 = $文本[$位置]
		if ($script:标题序列未闭合) {
			# 仍在 OSC 标题序列内部：整段丢弃直到终止符 BEL 或 ST(ESC\)
			if ($字符 -eq [char]7) {
				$script:标题序列未闭合 = $false
				$位置++
				continue
			}
			if ($字符 -eq [char]27) {
				# 可能是 ST，交给下方转义序列分支处理
				$script:标题序列未闭合 = $false
				continue
			}
			$位置++
			continue
		}
		if ($字符 -ne [char]27) {
			# 行内残留 CR 会让终端回车覆写同一行，一并丢弃
			if ($字符 -ne [char]13) { [void]$结果.Append($字符) }
			$位置++
			continue
		}
		# ESC 开头的序列
		if (($位置 + 1) -ge $文本.Length) {
			$位置++
			continue
		}
		$引导符 = $文本[$位置 + 1]
		if ($引导符 -eq '[') {
			# CSI 序列：ESC[ 参数字节(0x30-0x3F)* 中间字节(0x20-0x2F)* 终止字节(0x40-0x7E)
			$位置 += 2
			while ($位置 -lt $文本.Length -and [int][char]$文本[$位置] -ge 0x30 -and [int][char]$文本[$位置] -le 0x3F) { $位置++ }
			while ($位置 -lt $文本.Length -and [int][char]$文本[$位置] -ge 0x20 -and [int][char]$文本[$位置] -le 0x2F) { $位置++ }
			if ($位置 -lt $文本.Length) { $位置++ }
		} elseif ($引导符 -eq ']') {
			# OSC 序列：ESC]...BEL 或 ESC]...ST(ESC\)，可能被按行切分，闭合与否用标志跨调用跟踪
			$位置 += 2
			while ($位置 -lt $文本.Length) {
				if ($文本[$位置] -eq [char]7) { $位置++; break }
				if ($文本[$位置] -eq [char]27 -and ($位置 + 1) -lt $文本.Length -and $文本[$位置 + 1] -eq '\') { $位置 += 2; break }
				$位置++
			}
			if ($位置 -ge $文本.Length) { $script:标题序列未闭合 = $true }
		} else {
			# 两字符转义（ESC=、ESC> 等）：丢弃 ESC 与紧跟的一个字符
			$位置 += 2
		}
	}
	return $结果.ToString()
}

function 执行-扩展安装 {
	[CmdletBinding()]
	param(
		[Parameter(Mandatory = $true, Position = 0)]
		[Alias('目标服务器', '计算机名', 'IP', '主机')]
		[string]$远程主机,

		[string]$远程账户,

		# 0 表示未指定：将优先采用 ~/.ssh/config 中匹配到的 Port，仍无则用 22
		[int]$SSH端口 = 0,

		[ValidateSet('预览版', '稳定版')]
		[string]$本地版本,

		# 保活动作仅由扩展配置决定
		[Parameter(DontShow)]
		[switch]$仅服务保活,

		[Parameter(DontShow)]
		[switch]$移除服务保活,


		[switch]$含服务保活
	)

	function 取-本地VSCode信息 {
		param(
			[string]$指定版本
		)

		function 取-单个版本信息 {
			param(
				[string]$命令名,
				[string]$版本名,
				[string]$发布通道
			)

			$命令对象 = Get-Command $命令名 -ErrorAction SilentlyContinue | Select-Object -First 1
			if ($null -eq $命令对象) {
				return $null
			}

			$命令路径 = if ($命令对象.Path) { $命令对象.Path } else { $命令对象.Source }
			if ([string]::IsNullOrWhiteSpace($命令路径)) {
				return $null
			}

			# --version 失败属于预期情况（命令存在但无法执行或输出格式不符），
			# 其 stderr 在 PS 5.1 下会被提升为终止性错误，此处静默捕获并返回 $null，不影响后续版本探测逻辑
			try {
				$版本输出 = & $命令路径 --version
				if ($LASTEXITCODE -ne 0 -or $版本输出.Count -lt 2) {
					return $null
				}
			} catch {
				return $null
			}

			$提交号 = [string]($版本输出 | Select-Object -Skip 1 -First 1)
			$提交号 = $提交号.Trim()
			if ($提交号 -notmatch '^[0-9a-f]{40}$') {
				return $null
			}

			return [pscustomobject]@{
				版本名   = $版本名
				命令路径 = $命令路径
				命令名称 = $命令对象.Name
				发布通道 = $发布通道
				提交号   = $提交号
			}
		}

		$预览版信息 = 取-单个版本信息 -命令名 'code-insiders' -版本名 '预览版' -发布通道 'insider'
		$稳定版信息 = 取-单个版本信息 -命令名 'code' -版本名 '稳定版' -发布通道 'stable'

		if (-not [string]::IsNullOrWhiteSpace($指定版本)) {
			if ($指定版本 -eq '预览版') {
				if ($null -eq $预览版信息) {
					throw '用户指定了预览版，但本机未安装可用的 VS Code Insiders。'
				}
				return $预览版信息
			}

			if ($null -eq $稳定版信息) {
				throw '用户指定了稳定版，但本机未安装可用的 VS Code Stable。'
			}
			return $稳定版信息
		}

		if ($null -ne $预览版信息 -and $null -ne $稳定版信息) {
			throw '本机同时安装了预览版和稳定版。请通过 -本地版本 显式指定要使用的版本。'
		}

		if ($null -ne $预览版信息) { return $预览版信息 }
		if ($null -ne $稳定版信息) { return $稳定版信息 }

		throw '本机未检测到可用的 VS Code 预览版或稳定版。'
	}

	function 测试-通配符匹配 {
		param(
			[string]$模式,
			[string]$目标
		)

		# ssh 的 Host 模式支持 * 与 ? 通配符，转为正则后做整串匹配（大小写不敏感由 -match 默认行为保证）
		$正则 = '^' + [regex]::Escape($模式).Replace('\*', '.*').Replace('\?', '.') + '$'
		return $目标 -match $正则
	}

	function 取-SSH配置中的连接信息 {
		param(
			[string]$主机,
			[int]$用户指定端口
		)

		# 模拟 ssh 解析 ~/.ssh/config：直接传裸 IP/主机名时，ssh 自身的 Host 匹配只认命令行输入的别名，会导致用户名回退为本机用户。这里额外按 HostName 指令反查（也兼容 Host 通配符模式），让“主机 → 账户/端口”能从配置中查回，多块命中时遵循 ssh“同一关键字首个值生效”的合并规则。
		$配置文件路径 = Join-Path $env:USERPROFILE '.ssh\config'
		if (-not (Test-Path $配置文件路径)) {
			return [pscustomobject]@{ 用户 = ''; 端口 = 0 }
		}

		$块列表 = New-Object System.Collections.ArrayList
		$当前块 = $null
		foreach ($原始行 in (Get-Content $配置文件路径 -Encoding UTF8)) {
			$行 = $原始行.Trim()
			if ($行 -eq '' -or $行.StartsWith('#')) { continue }

			if ($行 -match '^([^=\s]+)\s*=\s*(.*)$') {
				$关键字 = $Matches[1]
				$参数 = $Matches[2].Trim()
			} elseif ($行 -match '^(\S+)\s+(.*)$') {
				$关键字 = $Matches[1]
				$参数 = $Matches[2].Trim()
			} else {
				continue
			}

			if ($关键字 -ieq 'Match') {
				# Match 块的条件由 ssh 运行时求值，无法本地模拟，保守地忽略其下指令，避免误取配置
				$当前块 = $null
				continue
			}

			if ($关键字 -ieq 'Host') {
				if ($null -ne $当前块) { [void]$块列表.Add($当前块) }
				$当前块 = @{ 模式列表 = @($参数 -split '\s+'); 主机名 = ''; 端口 = 0; 用户 = '' }
				continue
			}

			if ($null -eq $当前块) { continue }

			# ssh 语义：同一关键字首个出现的值生效
			if ($关键字 -ieq 'HostName' -and $当前块.主机名 -eq '') {
				$当前块.主机名 = $参数
			} elseif ($关键字 -ieq 'Port' -and $当前块.端口 -eq 0 -and $参数 -match '^\d+$') {
				$当前块.端口 = [int]$参数
			} elseif ($关键字 -ieq 'User' -and $当前块.用户 -eq '') {
				$当前块.用户 = $参数
			}
		}

		if ($null -ne $当前块) { [void]$块列表.Add($当前块) }

		$结果用户 = ''
		$结果端口 = 0
		foreach ($块 in $块列表) {
			# ssh 模式语义：任一否定模式（!开头）命中则整块排除；否则任一肯定模式命中即匹配；
			# 扩展点：HostName 指令与目标主机精确相等也视为命中（这是本机回退问题的修复核心）
			$被排除 = $false
			$正向命中 = $false
			foreach ($模式 in $块.模式列表) {
				if ($模式.StartsWith('!')) {
					if (测试-通配符匹配 -模式 $模式.Substring(1) -目标 $主机) { $被排除 = $true; break }
				} elseif (测试-通配符匹配 -模式 $模式 -目标 $主机) {
					$正向命中 = $true
				}
			}

			if ($被排除) { continue }
			if (-not ($正向命中 -or ($块.主机名 -ieq $主机))) { continue }

			# 用户已显式指定端口时，只接受未限定端口或端口一致的块，避免跨服务串账户
			if ($用户指定端口 -ne 0 -and $块.端口 -ne 0 -and $块.端口 -ne $用户指定端口) { continue }

			if ($结果用户 -eq '' -and $块.用户 -ne '') { $结果用户 = $块.用户 }
			if ($结果端口 -eq 0 -and $块.端口 -ne 0) { $结果端口 = $块.端口 }
			if ($结果用户 -ne '' -and $结果端口 -ne 0) { break }
		}

		return [pscustomobject]@{ 用户 = $结果用户; 端口 = $结果端口 }
	}

	function 取-SSH连接目标 {
		param(
			[string]$主机,
			[string]$账户
		)

		if ([string]::IsNullOrWhiteSpace($账户)) {
			return $主机
		}

		return ('{0}@{1}' -f $账户, $主机)
	}

	function 取-环境探测命令 {
		# 单条跨 shell 兼容（sh / cmd / PowerShell 5.1）的多行探测命令：每行在不适用的平台上要么输出可识别的垃圾、要么报非致命错误，解析端按标记/值形态筛选。
		# 行序有讲究：Windows 关键行在前（PowerShell 默认 shell 若配置文件设了 EAP=Stop，不存在的命令会终止后续行，此时 Linux 专用行丢失也无妨），Linux 关键行在后
		# 硬约束：命令行内绝不得出现双引号与圆括号——PS 5.1 向原生命令传字符串参数时不转义内部双引号，远端收到时已被剥掉；剥掉后裸露的 ( 对远端 bash 是语法错误，会中止整段脚本导致后续所有关键行丢失。所有取值行都用裸值输出，由解析端按值形态识别（Linux 词汇 / Windows 大写架构名 / 盘符路径 / 纯数字）；缺字段直接报错，不再逐项试探。
		# 命令正文存于 private\环境探测命令.txt（脚本正文一律独立成文件，不在字符串里内嵌），改正文前先读上面的硬约束
		return $script:脚本_环境探测命令
	}

	function 解析-环境报告 {
		param(
			[string[]]$输出
		)

		$系统类型 = 'Windows'
		$登录目录 = ''
		$PS主版本 = $null
		$原始架构 = ''
		$内核版本 = $null
		$Glibc版本 = $null
		$提交上限KB = $null
		$已提交KB = $null
		$提交模式 = $null
		foreach ($原始行 in $输出) {
			$行 = ([string]$原始行).Trim()
			if ($行 -eq 'Linux') {
				$系统类型 = 'Linux'
				continue
			}

			# 裸架构行：Linux 侧来自 uname -m（x86_64/aarch64/armv7l 等，位于 Linux 行之后），Windows 侧来自 powershell 行输出的 %PROCESSOR_ARCHITECTURE% 值（AMD64/ARM64 等）。
			# -match 默认大小写不敏感；竞速按需，缺失只影响竞速是否启用，不影响报告完整性
			if ($原始架构 -eq '' -and $行 -match '^(x86_64|amd64|aarch64|arm64|armv7l|armv6l|armhf|arm|x86)$') {
				$原始架构 = $行
				continue
			}

			# 注意：-match 会覆盖 $Matches，故捕获组必须在本分支内立即取出到变量后再做后续判断

			if ($行 -match '^HOMEDIR_SH=(.+)$') {
				$候选 = $Matches[1].Trim()
				if ($系统类型 -eq 'Linux' -and $登录目录 -eq '' -and $候选.StartsWith('/')) {
					$登录目录 = $候选.TrimEnd('/')
				}
				continue
			}

			if ($行 -match '^HOMEDIR_CMD=(.+)$') {
				$候选 = $Matches[1].Trim()
				if ($系统类型 -eq 'Windows' -and $登录目录 -eq '' -and $候选 -match '[\\/]' -and $候选 -notmatch '[%$]') {
					$登录目录 = $候选.TrimEnd('\', '/')
				}
				continue
			}

			# Linux 专用：内核发布（uname -r 裸值，如 3.10.0-1160.el7.x86_64）与 glibc（ldd --version 首行，如 ldd (GNU libc) 2.17）；随合并探测一次带回，免去为它们各开一次 SSH（慢速主机上每次往返可达数十秒）
			if ($null -eq $内核版本 -and $行 -match '^(\d+\.\d+)\.') {
				try { $内核版本 = [version]$Matches[1] } catch { $内核版本 = $null }
				continue
			}
			if ($null -eq $Glibc版本 -and $行 -match 'libc.*?(\d+\.\d+)\s*$') {
				try { $Glibc版本 = [version]$Matches[1] } catch { $Glibc版本 = $null }
				continue
			}

			# Linux 专用：内存提交额度（CommitLimit/Committed_AS 原样行 + OVERCOMMIT= 模式行），解析出余量供内存紧张预警
			if ($null -eq $提交上限KB -and $行 -match '^CommitLimit:\s+(\d+)') { $提交上限KB = [long]$Matches[1]; continue }
			if ($null -eq $已提交KB -and $行 -match '^Committed_AS:\s+(\d+)') { $已提交KB = [long]$Matches[1]; continue }
			if ($null -eq $提交模式 -and $行 -match '^OVERCOMMIT=(\d+)$') { $提交模式 = [int]$Matches[1]; continue }

			# Windows 默认 shell 为 PowerShell 时，探测命令中的 powershell 行直接输出裸路径（无标记前缀），按 Windows 路径形态识别
			if ($系统类型 -eq 'Windows' -and $登录目录 -eq '' -and $行 -match '^[A-Za-z]:\\') {
				$登录目录 = $行.TrimEnd('\', '/')
				continue
			}

			if ($系统类型 -eq 'Windows' -and $null -eq $PS主版本 -and $行 -match '^\d+$') {
				$PS主版本 = [int]$行
			}
		}

		$提交余量KB = $null
		$严格提交模式 = $false
		if ($null -ne $提交上限KB -and $null -ne $已提交KB) {
			$提交余量KB = [Math]::Max(0L, $提交上限KB - $已提交KB)
			$严格提交模式 = ($提交模式 -eq 2)
		}

		$完整 = if ($系统类型 -eq 'Linux') { $登录目录 -ne '' } else { ($登录目录 -ne '') -and ($null -ne $PS主版本) }

		return [pscustomobject]@{
			系统类型 = $系统类型
			登录目录 = $登录目录
			PS主版本 = $PS主版本
			原始架构 = $原始架构
			内核版本 = $内核版本
			Glibc版本 = $Glibc版本
			提交余量KB = $提交余量KB
			严格提交模式 = $严格提交模式
			完整 = $完整
		}
	}

	function 校验-环境报告 {
		param([pscustomobject]$报告)

		if ($null -eq $报告) { throw '单会话环境探测未返回报告，安装已中止。' }
		if (-not $报告.完整) {
			$缺失 = New-Object System.Collections.Generic.List[string]
			if ([string]::IsNullOrWhiteSpace($报告.登录目录)) { $缺失.Add('登录目录') }
			if (($报告.系统类型 -eq 'Windows') -and ($null -eq $报告.PS主版本)) { $缺失.Add('PowerShell 版本') }
			throw ('环境探测报告不完整（缺少 {0}；系统类型={1}），安装已中止，不再回退逐项试探。' -f ($缺失 -join '、'), $报告.系统类型)
		}
		return $报告
	}

	function 取-会话诊断摘要 {
		param(
			$会话,
			[AllowNull()][string[]]$标准输出
		)

		# SSH 的拒绝原因可能写在 stdout 而不是 stderr（例如 SFTP-only 服务），必须同时保留两路输出与退出码，不能把“未收到协议标记”当成根因。
		$详情 = New-Object System.Collections.Generic.List[string]
		try {
			if ($会话.进程.HasExited) { $详情.Add('SSH 退出码: ' + [string]$会话.进程.ExitCode) }
		} catch { }
		if ($null -eq $标准输出) {
			try { $标准输出 = @([string]$会话.标准输出.ReadToEnd() -split "`r?`n") } catch { $标准输出 = @() }
		}
		$输出文本 = (@($标准输出 | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join "`n").Trim()
		if ($输出文本.Length -gt 4000) { $输出文本 = $输出文本.Substring($输出文本.Length - 4000) }
		if ($输出文本 -match 'allows sftp connections only') {
			$详情.Add('远端仅允许 SFTP，禁止 SSH 命令执行，安装引导无法启动；请为该账户开放 SSH 登录 Shell，或改用具有命令执行权限的账户。')
		}
		if (-not [string]::IsNullOrWhiteSpace($输出文本)) { $详情.Add("远端标准输出:`n" + $输出文本) }
		try {
			$null = $会话.错误任务.Wait(2000)
			if ($会话.错误任务.IsCompleted) {
				$错误文本 = ([string]$会话.错误任务.Result).Trim()
				if ($错误文本.Length -gt 4000) { $错误文本 = $错误文本.Substring($错误文本.Length - 4000) }
				if (-not [string]::IsNullOrWhiteSpace($错误文本)) { $详情.Add("远端标准错误:`n" + $错误文本) }
			}
		} catch { }
		if ($详情.Count -eq 0) { return '远端未返回任何错误详情。' }
		return ($详情 -join "`n")
	}

	# 平台自动探测的 Windows 引导回执：用最小 PowerShell 探针（带连字符标记，避开官方安装脚本回显的干扰）经 ssh 直接执行。PS2 版打 __WINPROBE_PS2__，其余打 __WINPROBE_OK__；Linux 上命令会被当成不存在的 powershell 而报错退出（且无标记）。
	# 顺带上报待装产物（__WINPROBE_PENDING__ CLI 服务端）：判据与 remote-install-common.ps1 的已就位判定同源（CLI 落地 exe 存在；server 目录 product.json+bin 齐全），-R 供给路径据此在连接前只下载真正缺失的包，已装好的重连零下载。
	# 复用 执行-SSH命令带标准输入 的进程封装（免密参数与异步抽干 stderr），传一个无实际用途的极小 stdin 载荷（写完即关流）；每行回调检查标记。
	function 执行-Windows平台探测 {
		param(
			[string]$连接目标,
			[int]$端口,
			[string]$发布通道,
			[string]$提交号
		)

		$数据目录名 = if ($发布通道 -eq 'insider') { '.vscode-server-insiders' } else { '.vscode-server' }
		$cli基础名 = if ($发布通道 -eq 'insider') { 'code-insiders' } else { 'code' }
		$质量名 = if ($发布通道 -eq 'insider') { 'Insiders' } else { 'Stable' }
		$探针正文 = "if (`$PSVersionTable.PSVersion.Major -le 2) { Write-Output '__WINPROBE_PS2__'; exit 0 }`nWrite-Output '__WINPROBE_OK__'`n`$d = Join-Path `$HOME '__数据目录名__'`n`$p = @()`nif (-not (Test-Path -LiteralPath (Join-Path `$d '__CLI落地名__'))) { `$p += 'CLI' }`n`$s = Join-Path `$d 'cli\servers\__质量名__-__提交号__\server'`nif (-not ((Test-Path -LiteralPath (Join-Path `$s 'product.json')) -and (Test-Path -LiteralPath (Join-Path `$s 'bin')))) { `$p += '服务端' }`nWrite-Output ('__WINPROBE_PENDING__' + (`$p -join ' '))"
		$探针正文 = $探针正文.Replace('__数据目录名__', $数据目录名).Replace('__CLI落地名__', ('{0}-{1}.exe' -f $cli基础名, $提交号)).Replace('__质量名__', $质量名).Replace('__提交号__', $提交号)
		$探针码 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($探针正文))
		$命令行 = 'powershell -NoProfile -EncodedCommand {0}' -f $探针码
		$script:探测Windows标记 = $false
		$script:探测PS2标记 = $false
		$script:探测待装产物 = $null
		$标记回调 = {
			param($行)
			if ($行 -match '__WINPROBE_PS2__') { $script:探测PS2标记 = $true }
			if ($行 -match '__WINPROBE_OK__') { $script:探测Windows标记 = $true }
			if ($行 -match '__WINPROBE_PENDING__(.*)$') { $script:探测待装产物 = @($Matches[1].Trim() -split '\s+' | Where-Object { $_ }) }
		}
		try {
			执行-SSH命令带标准输入 -连接目标 $连接目标 -端口 $端口 -命令文本 $命令行 -标准输入文本 '__WINPROBE__' -超时秒 30 -每行回调 $标记回调
		} catch {
			# 探针失败（含命令不存在/超时）：一律视为非 Windows，保持原 Linux 错误。
			return $false
		}
		if ($script:探测PS2标记) { throw '远程 PowerShell 为 2.0（Win7 适配），当前扩展不支持该版本，安装已中止。' }
		return $script:探测Windows标记
	}

	function 初始化-SSH会话 {
		param($会话)

		# 单会话是唯一探测通道：失败立即报告真实原因，不再另起离散连接。
		$script:SSH密码选项 = @()
		$script:密码已注入 = $false
		if ($null -eq $会话) { throw '单会话对象为空，环境探测与安装已中止。' }
		if ($会话.进程.HasExited) {
			$错误摘要 = 取-会话诊断摘要 -会话 $会话
			throw ("单会话进程已退出，安装已中止。`n{0}" -f $错误摘要)
		}

		$会话探测 = 读取-会话探测 $会话
		if (-not $会话探测.完成) {
			$错误摘要 = 取-会话诊断摘要 -会话 $会话 -标准输出 $会话探测.行
			关闭-接管会话 $会话
			throw ("单会话探测未完成：未收到 PROBE_END，安装已中止，不再回退离散流程。`n{0}" -f $错误摘要)
		}
		Write-Host '检测到远程主机已配置免密登录，无需输入密码。'
		$报告 = 解析-环境报告 -输出 $会话探测.行
		return (校验-环境报告 -报告 $报告)
	}

	function 清除-SSH密码复用 {
		# 清理敏感状态（无害清理，逐条容错）
		if ($script:密码已注入) {
			Remove-Item Env:VSCODE_SSH密码 -ErrorAction SilentlyContinue
			Remove-Item Env:SSH_ASKPASS -ErrorAction SilentlyContinue
			Remove-Item Env:SSH_ASKPASS_REQUIRE -ErrorAction SilentlyContinue
			$script:密码已注入 = $false
		}
	}

	function 抛出-stdin启动中断($进程, $错误任务) {
		# 专用抛出点保证调用方能收到带类型的通道异常，而不是 PowerShell 对函数内终止错误的通用包装。
		$null = $进程.WaitForExit(30000)
		$退出描述 = if ($进程.HasExited) { '退出码 ' + [string]$进程.ExitCode } else { '进程仍未退出（PID ' + [string]$进程.Id + '）' }
		$错误摘要 = ''
		try { if ($错误任务.Wait(1000)) { $错误摘要 = ([string]$错误任务.Result).Trim() } } catch { }
		throw ('[stdin通道中断] SSH 在完整接收安装载荷前关闭了标准输入，远端安装尚未开始（{0}）。{1}' -f $退出描述, $错误摘要)
	}

	# 走标准输入下发载荷的 SSH 调用（Windows 单会话引导与平台探针专用）：自己起 ssh 进程、把载荷 + 引导结束标记经 BaseStream 写出后**立即关闭 stdin**，输出异步读并配硬超时看门狗。
	# 【Win32-OpenSSH exec stdin 的真实约束（2026-11-17 第六轮实测定论）】数据只在关流(EOF)后才整体送达远端：不关流时远端只读到首批字节；关流前本地可写出的上限约 2MB（2MB+关流 PASS，4MB 起 Write 永久阻塞——SSH 流控窗口耗尽）。故本函数只用于≤2MB 的载荷（安装脚本 gzip+base64 约 9KB、探针几十字节），写完必关流；大数据（安装包）绝不再走 stdin，改经 -R 远程端口转发 + 本地 HTTP 供给（direct-tcpip 通道，与 scp 同路径，实测 8MB 0.5s 哈希一致）。
	# -转发选项：形如 '-o ExitOnForwardFailure=yes -R 127.0.0.1:<远端端口>:127.0.0.1:<本地端口>'，原样拼在连接目标之前；转发失败时 ssh 立即退出（ExitOnForwardFailure），调用方换端口重试。
	function 执行-SSH命令带标准输入 {
		param(
			[string]$连接目标,
			[int]$端口,
			[string]$命令文本,
			[string]$标准输入文本,
			[int]$超时秒 = 240,
			[scriptblock]$每行回调,
			[string]$转发选项 = ''
		)

		$ssh命令 = Get-Command ssh -ErrorAction SilentlyContinue | Select-Object -First 1
		if ($null -eq $ssh命令) {
			throw '未找到 ssh 命令，无法连接远程服务器。'
		}

		$参数串 = '-p ' + $端口
		foreach ($项 in $script:SSH密码选项) { $参数串 = $参数串 + ' "' + $项 + '"' }
		if ($转发选项 -ne '') { $参数串 = $参数串 + ' ' + $转发选项 }
		$参数串 = $参数串 + ' ' + $连接目标 + ' "' + $命令文本 + '"'

		$psi = New-Object System.Diagnostics.ProcessStartInfo
		# .cmd/.bat 包装的 ssh（某些环境用批处理包装）不能被 CreateProcess 直接启动，包一层 cmd /c
		if ($ssh命令.Source -match '\.(cmd|bat)$') {
			$psi.FileName = 'cmd.exe'
			$psi.Arguments = '/c ""' + $ssh命令.Source + '" ' + $参数串 + '"'
		} else {
			$psi.FileName = $ssh命令.Source
			$psi.Arguments = $参数串
		}
		$psi.UseShellExecute = $false
		$psi.RedirectStandardInput = $true
		$psi.RedirectStandardOutput = $true
		$psi.RedirectStandardError = $true
		$psi.CreateNoWindow = $true
		try { $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
		try { $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8 } catch { }

		$进程 = [System.Diagnostics.Process]::Start($psi)
		# stderr 必须异步抽干：只重定向不读取，缓冲区写满（约 4KB）就会把远端进程堵住 → 表现为"挂死"，与被替换掉的管道式写法是同一类故障，这里一并根除（仓库既有的 预热直连 也是这么做的）
		$错误任务 = $进程.StandardError.ReadToEndAsync()
		$载荷已送出 = $false
		$截止 = (Get-Date).AddSeconds($超时秒)
		$已超时 = $false
		$有效行数 = 0
		# 启动层截止：生产同形态实测健康主机从建连到引导打出「载荷已到达」回执只要 5.8 秒（回执在引导做任何重活之前打，且远端读 stdin 本身有 90 秒界限），故 90 秒内一行有效输出都没有 = 远端启动/读取/回传链路未产出回执，不必白等满 240 秒的安装段超时；零输出本身不能证明远端进程没有启动（2026-10-24 B 服务器实测）。
		$启动截止 = (Get-Date).AddSeconds([Math]::Min(90, $超时秒))
		$启动层挂死 = $false
		$原EAP = $ErrorActionPreference
		try {
			$ErrorActionPreference = 'Continue'
			# 载荷一次性写入后紧跟引导结束标记行，随即 Close() 送 EOF：Win32-OpenSSH exec 会话的 stdin 数据只在关流后整体送达（见函数头注释），载荷远小于 2MB 写窗口，写完即关是唯一可靠形态。
			# 载荷是 base64 文本（纯 ASCII），BaseStream 裸字节写出，避开 StreamWriter 的字符编码/换行转换。注意 .NET Framework 的 Process.StandardInput 属性首次访问即把 UTF-8 BOM 前导写进管道（发生在我们写载荷之前，裸写躲不开；2026-11-17 实测取证），故远端 windows-stdin-bootstrap.ps1 负责剥掉流开头的 EF BB BF（前导只出现一次、在载荷之前）。
			$载荷字节 = [System.Text.Encoding]::ASCII.GetBytes($标准输入文本)
			$标记字节 = [System.Text.Encoding]::ASCII.GetBytes("`n__BOOTSTRAP_END__`n")
			try {
				$进程.StandardInput.BaseStream.Write($载荷字节, 0, $载荷字节.Length)
				$进程.StandardInput.BaseStream.Write($标记字节, 0, $标记字节.Length)
				$进程.StandardInput.Flush()
				$进程.StandardInput.Close()
				$载荷已送出 = $true
			} catch {
				抛出-stdin启动中断 $进程 $错误任务
			}
			# 本地侧检查点：写出完成并关流说明载荷已交给 ssh.exe，此后若再无任何有效输出，挂点必在远端/连接层而非载荷没送出去——事后取证时这行日志就是分界线
			Write-Host ('[单会话] 载荷已写出 {0} 字节并关闭标准输入，等待远端引导回执…' -f $载荷字节.Length)

			$script:标题序列未闭合 = $false
			# 注意：本循环以 `& $处理行 $行` 直接调用（不是 ForEach-Object 的管道调用），
			# 所以行处理器**必须用 param 接收实参**。写成 `[string]$_` 只在管道调用下才取到内容：
			# 实测那样取值恒为空串，后果是远端每一行都变空行——竞速标记进不了回调、本地供给永不启动（只剩远端独自下载），
			# 且空行仍算“有进展”把看门狗截止时间一路顺延（实测 448 秒 > 240 秒也没被杀），表现为“远端在跑、本地一片静默”。
			$诊断源 = [pscustomobject]@{ 进程 = $进程; 错误任务 = $错误任务 }
			$处理行 = {
				param([string]$文本行)
				$文本 = 剥离-终端控制序列 $文本行
				# 远端 powershell 在非控制台 stdio 下会把进度记录序列化成 CLIXML 噪声，滤掉不进日志
				if ($文本 -match '^(#< CLIXML|<Objs|</Objs>)') { return }
				# 帧文件落盘失败：分两类。①目标文件被占用（并发/卡死会话的同名落盘，2026-11-17 B 服务器实证）：只告警不中止——远端接收器已排干帧体保持通道对齐，本地上传器会换会话唯一落盘名重试，杀掉会话反而把本能自愈的竞速整条打死；②其余（磁盘满/配额/真截断）：立即带 stderr 诊断中止并杀进程树，不得只归因“传输错位”
				if ($文本 -match '^__FRAME_TRUNCATED__') {
					if ($文本 -match 'being used by another process') {
						Write-Host ('[帧上传] 远端落盘目标被占用（将换唯一名重试，不中止会话）：' + $文本)
					} else {
						$详情 = 取-会话诊断摘要 -会话 $诊断源 -标准输出 @()
						try { & taskkill /PID $进程.Id /T /F 2>&1 | Out-Null } catch { }
						throw ("远端帧文件接收或落盘失败：{0}`n{1}" -f $文本, $详情)
					}
				}
				if (-not (登记-竞速快照 $文本)) {
					Write-Host $文本
					if ($每行回调) { & $每行回调 $文本 }
				}
				转发-供给日志
				推进-统一竞速汇报
			}
			$读任务 = $进程.StandardOutput.ReadLineAsync()
			while ($true) {
				推进-统一竞速汇报
				if ($读任务.Wait(500)) {
					$行 = $读任务.Result
					if ($null -eq $行) { break }    # 读到 null = 远端标准输出已关闭
					& $处理行 $行
					# 只有“有效行”才算进展：空行与 CLIXML 序列化噪声不得顺延看门狗截止时间
					# （实测：行处理器取错变量时每一行都变空串，空流一路顺延，448 秒 > 240 秒看门狗也没触发）
					if ($行.Trim() -ne '' -and $行 -notmatch '^(#< CLIXML|<Objs|</Objs>)') {
						$有效行数++
						$截止 = (Get-Date).AddSeconds($超时秒)
					}
					$读任务 = $进程.StandardOutput.ReadLineAsync()
					continue
				}
				if ($进程.HasExited) {
					# 进程已结束：把异步读里已就绪的剩余行取干净再收尾
					while ($读任务.Wait(0)) {
						$行 = $读任务.Result
						if ($null -eq $行) { break }
						& $处理行 $行
						$读任务 = $进程.StandardOutput.ReadLineAsync()
					}
					break
				}
				if ((Get-Date) -gt $截止) { $已超时 = $true; break }
				# 启动层快速判死：一行有效输出都没收到过且超过启动截止 → 远端启动/读取/回传链路未产出回执，立即判死重试而非盲等安装段超时；不要把零输出解释成远端进程一定不存在
				if ($有效行数 -eq 0 -and (Get-Date) -gt $启动截止) { $已超时 = $true; $启动层挂死 = $true; break }
			}
		} finally {
			# 收尾兜底关 stdin（正常路径已在写出段关闭；读循环抛异常时此处保证不留半开管道）
			try { $进程.StandardInput.Close() } catch { }
			$ErrorActionPreference = $原EAP
		}

		if (-not $载荷已送出) { 抛出-stdin启动中断 $进程 $错误任务 }
		if ($已超时) {
			# 看门狗：挂死的会话必须连整棵进程树一起清掉，否则本地 ssh 与远端 powershell 会双双留着占会话
			try { & taskkill /PID $进程.Id /T /F 2>&1 | Out-Null } catch { }
			try { if (-not $进程.HasExited) { $进程.Kill() } } catch { }
			if ($启动层挂死) {
				# 只能断言“本地未收到回执”，不能据此断言“远端引导未启动”：B 服务器实测远端进程已启动，却卡在 Console.In 的全量读取调用里（连 Task 都不返回，90 秒等待无法执行）。新引导已改用原始 stdin 的 StreamReader；诊断必须保留连接建立、远端读取、输出回传三种可能，避免再次把排障引向僵尸会话或安装脚本。
				throw ('[stdin超时] 标准输入通道 {0} 秒内未收到远端任何有效输出（载荷已完整写出并关闭）：远端可能尚未启动，也可能已启动但卡在标准输入读取或输出回传；当前无法仅凭本地零输出区分。请用远端体检与生产同形态复现核对远端进程和读取状态，不要直接归因为僵尸会话或安装脚本。已终止 ssh 进程树（PID {1}）。' -f [Math]::Min(90, $超时秒), $进程.Id)
			}
			throw ('[stdin超时] 标准输入通道收到 {0} 行有效输出后 {1} 秒再无进展（安装脚本静默段超过看门狗），已按看门狗终止 ssh 进程树（PID {2}）。远端可能残留 powershell，连接可安全重试。' -f $有效行数, $超时秒, $进程.Id)
		}
		if (-not $进程.WaitForExit(30000)) {
			try { & taskkill /PID $进程.Id /T /F 2>&1 | Out-Null } catch { }
			throw '[stdin超时] ssh 进程在读完后 30 秒内未退出，已强制终止。'
		}
		$退出码 = $进程.ExitCode
		if ($退出码 -ne 0) {
			# 远端 stderr 一并带出：否则失败时只剩一个退出码，排障要重新连一次才能看到真实原因
			$错误摘要 = ''
			try {
				if ($错误任务.IsCompleted) {
					$错误文本 = [string]$错误任务.Result
					if (-not [string]::IsNullOrWhiteSpace($错误文本)) { $错误摘要 = '；远端 stderr 摘要: ' + $错误文本.Substring(0, [Math]::Min(300, $错误文本.Length)).Trim() }
				}
			} catch { }
			throw ('SSH 执行失败（标准输入通道），退出码: {0}{1}' -f $退出码, $错误摘要)
		}
	}

	function 取-远程架构标识 {
		param(
			[string]$原始架构,
			[string]$系统类型
		)

		# 把探测到的原始架构（uname -m / %PROCESSOR_ARCHITECTURE%）映射为下载 artifact 使用的架构标识；无法识别返回空串（竞速不启用，远程单独下载）
		if ([string]::IsNullOrWhiteSpace($原始架构)) { return '' }
		if ($系统类型 -eq 'Linux') {
			switch -Regex ($原始架构.ToLowerInvariant()) {
				'^(x86_64|amd64)$' { return 'linux-x64' }
				'^(aarch64|arm64)$' { return 'linux-arm64' }
				'^(armv7l|armv6l|armhf|arm)$' { return 'linux-armhf' }
				default { return '' }
			}
		} else {
			switch ($原始架构.ToUpperInvariant()) {
				'AMD64' { return 'win32-x64' }
				'X64' { return 'win32-x64' }
				'ARM64' { return 'win32-arm64' }
				default { return '' }
			}
		}
	}

	function 取-CLI下载地址 {
		param(
			[string]$发布通道,
			[string]$提交号,
			[string]$架构标识
		)

		# CLI 下载 artifact 与官方引导规则一致：armhf 用 cli-linux-armhf，Linux 其余用 cli-alpine-<短架构>，Windows 用 cli-win32-<短架构>
		$artifact名 = switch ($架构标识) {
			'linux-x64' { 'cli-alpine-x64' }
			'linux-arm64' { 'cli-alpine-arm64' }
			'linux-armhf' { 'cli-linux-armhf' }
			'win32-x64' { 'cli-win32-x64' }
			'win32-arm64' { 'cli-win32-arm64' }
			default { '' }
		}
		if ($artifact名 -eq '') { return '' }
		return ('https://update.code.visualstudio.com/commit:{0}/{1}/{2}' -f $提交号, $artifact名, $发布通道)
	}

	function 初始化-竞速上下文 {
		param(
			[pscustomobject]$环境,
			[string]$发布通道,
			[string]$提交号,
			[switch]$需要sysroot材料
		)

		# 汇总竞速所需信息：暂存目录（登录目录下 .vscode-server[-insiders]/race-<提交号>）与逐产物的包名/标记名/下载地址。
		# 竞速按产物独立进行（CLI 与服务端各竞速一次）：哪边能下载就由哪边供给，单边断网时另一边照样补上，互不拖累。
		# 登录目录或架构无法确定时返回 $null，主流程将替换占位符为空串（远程脚本回退单独下载）
		if ([string]::IsNullOrWhiteSpace($环境.登录目录)) { return $null }
		$架构标识 = 取-远程架构标识 -原始架构 $环境.原始架构 -系统类型 $环境.系统类型
		if ($架构标识 -eq '') { return $null }

		$数据目录名 = if ($发布通道 -eq 'insider') { '.vscode-server-insiders' } else { '.vscode-server' }
		if ($环境.系统类型 -eq 'Linux') {
			$分隔符 = '/'
			$包扩展名 = '.tar.gz'
		} else {
			$分隔符 = '\'
			$包扩展名 = '.zip'
		}

		$暂存目录 = ($环境.登录目录.TrimEnd('/', '\') + $分隔符 + $数据目录名 + $分隔符 + ('race-{0}' -f $提交号))
		$服务端下载地址 = ('https://vscode.download.prss.microsoft.com/dbazure/download/{0}/{1}/vscode-server-{2}{3}' -f $发布通道, $提交号, $架构标识, $包扩展名)
		$CLI下载地址 = 取-CLI下载地址 -发布通道 $发布通道 -提交号 $提交号 -架构标识 $架构标识

		# 远程侧约定的包名与标记名（与远程脚本内的命名保持一致；完成标记带架构后缀防串包，取消标记按产物区分让本地供给逐产物止损）
		$产物列表 = @(
			[pscustomobject]@{ 产物名 = 'CLI'; 下载地址列表 = @($CLI下载地址); 本地文件名 = ''; 远程包名 = ('LOCAL_CLI{0}' -f $包扩展名); 完成标记名 = ('LOCAL_CLI_DONE.{0}' -f $架构标识); 取消标记名 = 'LOCAL_CLI_CANCEL' }
			[pscustomobject]@{ 产物名 = '服务端'; 下载地址列表 = @($服务端下载地址); 本地文件名 = ''; 远程包名 = ('LOCAL{0}' -f $包扩展名); 完成标记名 = ('LOCAL_DONE.{0}' -f $架构标识); 取消标记名 = 'LOCAL_CANCEL' }
		)
		# sysroot 素材并入同一套竞速（旧 glibc 主机）：与 CLI/服务端同规则双端供给、断点续传，任一边能取到即可部署；素材文件名自带版本号，本地缓存名保持稳定跨提交号复用（.job 交接文件另按 race-supply-<提交号>-<名> 命名落 TEMP 根目录，上传器照常发现）
		if ($需要sysroot材料) {
			foreach ($素材 in 取-sysroot素材清单) {
				$产物列表 += [pscustomobject]@{ 产物名 = $素材.文件名; 下载地址列表 = @($素材.地址列表); 本地文件名 = ('vscode-sysroot-bundle\{0}' -f $素材.文件名); 远程包名 = $素材.文件名; 完成标记名 = ('LOCAL_BUNDLE_DONE.{0}' -f $素材.文件名); 取消标记名 = ('BUNDLE_CANCEL.{0}' -f $素材.文件名) }
			}
		}

		return [pscustomobject]@{
			暂存目录 = $暂存目录
			包扩展名 = $包扩展名
			提交号 = $提交号
			分隔符 = $分隔符
			架构标识 = $架构标识
			产物列表 = $产物列表
		}
	}

	function 启动-本地竞速供给 {
		param(
			[pscustomobject]$竞速上下文,
			[string]$系统类型
		)

		# 供给以独立子 powershell 进程运行（不再是 Start-Job 的同进程 runspace）：Start-Job 无法中断阻塞的网络调用，而子进程可在任意步骤被 taskkill /T /F 整树终止，实现真正的零轮询即时取消。单连接纪律：供给进程只下载、不建任何 SSH/scp 连接，产物经 .job 交接给主会话帧上传器。CLI 与服务端交给同一个组合协调器同时启动、共享汇报周期；sysroot 素材仍按独立产物供给。参数经 Clixml 文件传入子进程（避开命令行转义与 PS 5.1 原生 stderr 陷阱）；stdout/stderr 重定向到日志文件，收尾时回收打印。
		$组合产物 = @($竞速上下文.产物列表 | Where-Object { $_.产物名 -in @('CLI', '服务端') })
		if ($组合产物.Count -eq @($竞速上下文.产物列表).Count -and $组合产物.Count -gt 0) {
			$控制目录 = Join-Path $env:TEMP ('race-coordinator-' + ([guid]::NewGuid().ToString('N')))
			$null = New-Item -ItemType Directory -Force -Path $控制目录
			$参数文件 = Join-Path $控制目录 '组合参数.xml'
			$配置列表 = @($组合产物 | ForEach-Object {
				[pscustomobject]@{
					产物名 = $_.产物名; 暂存目录 = $竞速上下文.暂存目录
					下载地址列表 = @($_.下载地址列表); 本地文件名 = [string]$_.本地文件名; 远程包名 = $_.远程包名; 完成标记名 = $_.完成标记名; 取消标记名 = $_.取消标记名
					系统类型 = $系统类型; 分隔符 = $竞速上下文.分隔符; 提交号 = $竞速上下文.提交号; 架构标识 = $竞速上下文.架构标识; 父进程ID = $PID
				}
			})
			[pscustomobject]@{ 控制目录 = $控制目录; 产物列表 = $配置列表 } | Export-Clixml -LiteralPath $参数文件
			$日志文件 = Join-Path $env:TEMP ('race-supply-log-{0}.txt' -f ([guid]::NewGuid().ToString('N')))
			$错误文件 = Join-Path $env:TEMP ('race-supply-err-{0}.txt' -f ([guid]::NewGuid().ToString('N')))
			$协调脚本 = Join-Path $script:模块根目录 'private\local-race-coordinator.ps1'
			$powershell命令 = Get-Command powershell -ErrorAction SilentlyContinue | Select-Object -First 1
			$powershellExe = if ($powershell命令) { $powershell命令.Source } else { 'powershell.exe' }
			$进程 = Start-Process -FilePath $powershellExe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $协调脚本), ('"{0}"' -f $参数文件)) -RedirectStandardOutput $日志文件 -RedirectStandardError $错误文件 -WindowStyle Hidden -PassThru
			[void]$script:供给日志登记.Add([pscustomobject]@{ 产物名 = '组合'; 路径 = $日志文件; 已读字节 = [long]0; 残段 = '' })
			[void]$script:供给日志登记.Add([pscustomobject]@{ 产物名 = '组合'; 路径 = $错误文件; 已读字节 = [long]0; 残段 = '' })
			return [pscustomobject]@{ 产物名 = '组合'; 进程 = $进程; 日志路径 = $日志文件; 错误路径 = $错误文件; 参数文件路径 = $参数文件; 控制目录 = $控制目录 }
		}
		$供给列表 = @()
		foreach ($产物 in $竞速上下文.产物列表) {
			$参数文件 = Join-Path $env:TEMP ('race-supply-param-{0}.xml' -f ([guid]::NewGuid().ToString('N')))
			$日志文件 = Join-Path $env:TEMP ('race-supply-log-{0}.txt' -f ([guid]::NewGuid().ToString('N')))
			$错误文件 = Join-Path $env:TEMP ('race-supply-err-{0}.txt' -f ([guid]::NewGuid().ToString('N')))

			@{
				产物名 = $产物.产物名
				暂存目录 = $竞速上下文.暂存目录
				下载地址列表 = @($产物.下载地址列表)
				本地文件名 = [string]$产物.本地文件名
				远程包名 = $产物.远程包名
				完成标记名 = $产物.完成标记名
				取消标记名 = $产物.取消标记名
				系统类型 = $系统类型
				分隔符 = $竞速上下文.分隔符
				提交号 = $竞速上下文.提交号
				架构标识 = $竞速上下文.架构标识
				# 父进程（本模块宿主）ID：子进程靠它做「父死即自终止」看护。主模块可能被 VS Code 直接杀掉（连接超时/用户取消），此时根本走不到下方的 等待-供给进程并回收日志，子进程会变成孤儿继续把 190MB 下完并死握共用缓存文件（实测堵死下一个连接八分钟）。0 = 不启用看护。
				父进程ID = $PID
			} | Export-Clixml -LiteralPath $参数文件

			$供给脚本 = Join-Path $script:模块根目录 'private\local-supply.ps1'
			$powershell命令 = Get-Command powershell -ErrorAction SilentlyContinue | Select-Object -First 1
			$powershellExe = if ($powershell命令) { $powershell命令.Source } else { 'powershell.exe' }

			$进程 = Start-Process -FilePath $powershellExe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $供给脚本), ('"{0}"' -f $参数文件)) -RedirectStandardOutput $日志文件 -RedirectStandardError $错误文件 -WindowStyle Hidden -PassThru

			$供给列表 += [pscustomobject]@{
				产物名 = $产物.产物名
				进程 = $进程
				日志路径 = $日志文件
				错误路径 = $错误文件
				参数文件路径 = $参数文件
			}
			# 登记子进程日志供 转发-供给日志 增量转出（本地下载/上传进度随产生上屏）
			[void]$script:供给日志登记.Add([pscustomobject]@{ 产物名 = $产物.产物名; 路径 = $日志文件; 已读字节 = [long]0; 残段 = '' })
			[void]$script:供给日志登记.Add([pscustomobject]@{ 产物名 = $产物.产物名; 路径 = $错误文件; 已读字节 = [long]0; 残段 = '' })
		}
		return $供给列表
	}

	function 停止-供给进程树 {
		param(
			$供给
		)

		# 击杀供给进程树（$供给 可为单个供给对象或数组，逐个处理）：taskkill /T 整树终止（供给只下载不建连接，终止的就是阻塞中的下载与其派生子进程）；
		# PS 5.1 的 .NET Process.Kill() 只杀单进程不含子进程，更无法中断子进程内阻塞的网络调用，故用 taskkill。
		foreach ($单个供给 in @($供给)) {
			if ($null -eq $单个供给 -or $null -eq $单个供给.进程) { continue }
			$proc = $单个供给.进程
			try { $proc.Refresh() } catch { }
			if ($proc.HasExited) { continue }
			$原始EAP = $ErrorActionPreference
			try {
				$ErrorActionPreference = 'Continue'
				$null = & taskkill.exe /PID $proc.Id /T /F 2>&1
			} finally {
				$ErrorActionPreference = $原始EAP
			}
		}
	}

	function 停止-指定产物供给 {
		param($供给, [string]$产物名)
		# 组合协调器用逐产物停止文件只结束对应下载；独立供给仍直接终止进程树。
		foreach ($单个 in @($供给)) {
			if ($单个.产物名 -eq '组合' -and -not [string]::IsNullOrWhiteSpace([string]$单个.控制目录)) {
				$null = New-Item -ItemType Directory -Force -Path $单个.控制目录 -ErrorAction SilentlyContinue
				Set-Content -LiteralPath (Join-Path $单个.控制目录 ($产物名 + '.stop')) -Value '停止' -Encoding ASCII -ErrorAction SilentlyContinue
			} elseif ($单个.产物名 -eq $产物名) {
				停止-供给进程树 -供给 $单个
			}
		}
	}

	function 转发-供给日志 {
		param([switch]$收尾)

		转发-帧上传事件
		# 增量转出供给子进程日志（[本地供给-产物名] 前缀，与收尾打印同格式）：按登记的字节偏移续读，半行残段留待拼齐再发；-收尾 把残段也作为一行发出。日志文件用共享读打开（子进程仍在写），读不到按缺失跳过
		foreach ($登记 in @($script:供给日志登记)) {
			$新增文本 = ''
			try {
				$读取流 = New-Object System.IO.FileStream($登记.路径, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
				try {
					[void]$读取流.Seek($登记.已读字节, [System.IO.SeekOrigin]::Begin)
					$读取器 = New-Object System.IO.StreamReader($读取流, [System.Text.Encoding]::Default)
					$新增文本 = $读取器.ReadToEnd()
					$登记.已读字节 = $读取流.Position
				} finally {
					$读取流.Dispose()
				}
			} catch {
				continue
			}
			$段落 = @(($登记.残段 + $新增文本) -split "`r?`n")
			$登记.残段 = $段落[$段落.Count - 1]
			if ($段落.Count -gt 1) {
				foreach ($行 in $段落[0..($段落.Count - 2)]) {
					if (登记-竞速快照 $行) { continue }
					if ($行 -match '^\[本地供给-(?<产物>CLI|服务端)\].*本地下载完成') { 完成-竞速端点 '本地' $Matches['产物'] }
					if ($行 -match '^\[本地供给-') { Write-Host $行 } else { Write-Host ('[本地供给-{0}] {1}' -f $登记.产物名, $行) }
				}
			}
		}
		if ($收尾) {
			foreach ($登记 in @($script:供给日志登记)) {
				if (-not [string]::IsNullOrEmpty($登记.残段)) {
					# 残段也可能是统一事件协议，必须继续入队，不能在收尾时把协议文本当普通日志直出。
					if (-not (登记-竞速快照 $登记.残段)) {
						if ($登记.残段 -match '^\[本地供给-') { Write-Host $登记.残段 } else { Write-Host ('[本地供给-{0}] {1}' -f $登记.产物名, $登记.残段) }
					}
					$登记.残段 = ''
				}
			}
		}
		推进-统一竞速汇报
	}

	function 刷新-接管输出缓冲 {
		# 主输出缓冲由「新行到达」触发刷出，远端安静时段没有新行就不会刷；等待滴答里调用接管安装实现注册的钩子补刷（模块被单独调用时无此钩子，跳过）
		$钩子 = Get-Variable -Name 接管安装刷出缓冲钩子 -Scope Global -ValueOnly -ErrorAction SilentlyContinue
		if ($null -ne $钩子) {
			& $钩子
		}
	}

	function 等待-供给进程并回收日志 {
		param(
			$供给
		)

		# 收尾：兜底击杀残留供给进程树、等待退出，补发日志残余（正文已随产生实时转发，见 转发-供给日志），再删除临时文件（均失败无害）
		foreach ($单个供给 in @($供给)) {
			if ($null -eq $单个供给) { continue }
			停止-供给进程树 -供给 $单个供给
			if ($null -ne $单个供给.进程) {
				try { $null = $单个供给.进程.WaitForExit(10000) } catch { }
			}
		}
		转发-供给日志 -收尾
		foreach ($单个供给 in @($供给)) {
			if ($null -eq $单个供给) { continue }
			foreach ($临时文件 in @($单个供给.日志路径, $单个供给.错误路径, $单个供给.参数文件路径)) {
				if (-not [string]::IsNullOrWhiteSpace($临时文件)) {
					Remove-Item -LiteralPath $临时文件 -Force -ErrorAction SilentlyContinue
				}
			}
		}
	}

	function 取-sysroot素材清单 {
		# sysroot 素材定义（glibc/libstdc++/libgcc 的 CentOS 8 RPM + patchelf 0.18 静态二进制，共约 5MB）：本地供给与远程自下载共用同一地址列表
		# vault.centos.org 对无 UA 请求返回 403，故走清华/阿里镜像并显式 UA；patchelf 用 GitHub Release 官方静态包（0.17.x 有 segfault 问题，官方要求 >= 0.18），并附 GitHub 加速镜像作备源（部分网络 GitHub 直连不可达，实测 ghfast.top 可达）
		$镜像前缀列表 = @(
			'https://mirrors.tuna.tsinghua.edu.cn/centos-vault/8.5.2111/BaseOS/x86_64/os/Packages',
			'https://mirrors.aliyun.com/centos-vault/8.5.2111/BaseOS/x86_64/os/Packages'
		)
		$清单 = New-Object System.Collections.ArrayList
		foreach ($rpm名称 in @('glibc-2.28-164.el8.x86_64.rpm', 'libstdc++-8.5.0-4.el8_5.x86_64.rpm', 'libgcc-8.5.0-4.el8_5.x86_64.rpm')) {
			[void]$清单.Add([pscustomobject]@{ 文件名 = $rpm名称; 地址列表 = @($镜像前缀列表 | ForEach-Object { $_ + '/' + $rpm名称 }) })
		}
		$patchelf地址 = 'https://github.com/NixOS/patchelf/releases/download/0.18.0/patchelf-0.18.0-x86_64.tar.gz'
		[void]$清单.Add([pscustomobject]@{
			文件名 = 'patchelf-0.18.0-x86_64.tar.gz'
			地址列表 = @($patchelf地址, ('https://ghfast.top/{0}' -f $patchelf地址), ('https://gh-proxy.com/{0}' -f $patchelf地址))
		})
		return @($清单)
	}

	function 构造-保活部署文本 {
		param(
			[string]$远程登录目录,
			[string]$提交号,
			[string]$发布通道,
			[ValidateSet('部署', '移除')][string]$动作,
			[string]$包装模板远程路径,
			[string]$改名模板远程路径
		)

		# 保活部署脚本的占位符填充：把 Remote-SSH exec server 的启动入口 CLI（<数据根目录>/code[-insiders]-<提交号>）替换为包装脚本
		# （真正启动的 command-shell 以「双 fork + setsid」拉起、与 sshd 会话祖先链断开而存活；真身另存数据目录之外避开官方 GC）
		$根目录 = $远程登录目录.TrimEnd('/', '\')
		$数据目录名 = if ($发布通道 -eq 'insider') { '.vscode-server-insiders' } else { '.vscode-server' }
		$CLI基础名 = if ($发布通道 -eq 'insider') { 'code-insiders' } else { 'code' }

		$文本 = $script:脚本_服务保活部署
		$文本 = $文本.Replace('__动作__', $动作)
		$文本 = $文本.Replace('__数据目录__', ($根目录 + '/' + $数据目录名))
		$文本 = $文本.Replace('__服务保活目录__', ($根目录 + '/.vscode-persistent'))
		$文本 = $文本.Replace('__CLI文件名__', ($CLI基础名 + '-' + $提交号))
		$文本 = $文本.Replace('__当前提交号__', $提交号)
		$文本 = $文本.Replace('__发布通道__', $发布通道)
		$文本 = $文本.Replace('__改名器路径__', $改名模板远程路径)
		return $文本.Replace('__包装脚本路径__', $包装模板远程路径)
	}

	function 生成-接管编排脚本 {
		param(
			[string]$暂存目录,
			[string]$兼容性目录
		)

		# 单会话编排脚本：模板存于 private\接管编排脚本模板.sh（脚本正文一律独立成文件，不在字符串里内嵌），把 sysroot 部署、安装、原生补丁、保活检修、收尾清理串成一个 sh 脚本，由 执行-接管编排 随同一批阶段文件上传后一次性执行（每次 SSH 连接的开销在慢速主机上不可接受）。
		# 各阶段段落以对应阶段文件是否上传为门（上传条件与阶段启用条件一一对应），未上传即整段跳过，与旧的按需拼接等价；阶段失败语义不变：安装按其退出码中止、sysroot/保活失败中止（20/21）、原生补丁失败仅告警。
		return $script:脚本_接管编排模板.Replace('__暂存目录__', $暂存目录).Replace('__兼容性目录__', $兼容性目录)
	}

	function 建立-接管会话 {
		param(
			[string]$连接目标,
			[int]$端口,
			[string]$预备命令
		)

		# 单会话帧协议：一条 SSH 连接内完成 探测 → 等待本地备好阶段文件 → 逐帧上传 → 就地执行 全程。
		# 远端引导体经 base64 编码后由 echo | base64 -d 写入远端临时文件再由 sh 执行（写文件而不在命令里内嵌正文，任何 POSIX 登录 shell 都能启动、彻底避开引号/括号转义问题；关键：sh 的 stdin 必须是 ssh 通道本身，帧循环才能收到后续帧——不能用 echo | base64 -d | sh，那样 sh 的 stdin 是脚本管道、读完即 EOF，帧循环秒退且看似成功）；缺少 sh/base64 或连接失败会直接报错，不再回退离散流程。
		# stdin 是帧通道，四类帧：__FILE__（<字节数>\n<裸名>\n<裸字节>，落盘 $HOME/）、__CMD__（一行命令静默执行，用于改名+写标记，帧序即“先文件后改名”的原子序，坏包/截断包永远不会被就位）、__RUN__（一行命令，后台起编排，输出继承会话 stdout 回传，结束时回传 __ORCH_EXIT__=N 退出码）、__EXIT__（收尾退循环）。编排运行期间帧循环不退，供给产物的上传帧可随时插入——单会话由主线程（读输出）与上传器线程（写帧）双工占用；写入仅由一方执行，无并发写入风险。
		$帧循环 = $script:脚本_会话帧循环
		$引导体 = ((取-环境探测命令) -replace "`r`n", "`n")
		if (-not [string]::IsNullOrWhiteSpace($预备命令)) {
			$引导体 = $引导体 + "`n" + $预备命令
		}
		$引导体 = $引导体 + "`n" + $帧循环
		$编码 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($引导体))
		# 引导体先落远端临时文件再由 sh 执行：sh 的 stdin 得以保持为 ssh 通道（帧循环的 read 收帧）；不用 echo | base64 -d | sh 是因为那样 sh 的 stdin 是脚本管道、读完即 EOF，帧循环秒退且退出码 0 看似成功
		$临时名 = '.vscode-boot-' + ([guid]::NewGuid().ToString('N').Substring(0, 8)) + '.sh'
		$启动命令 = 'echo ' + $编码 + ' | base64 -d > ~/' + $临时名 + ' && sh ~/' + $临时名 + '; rm -f ~/' + $临时名

		$ssh命令 = Get-Command ssh -ErrorAction SilentlyContinue | Select-Object -First 1
		if ($null -eq $ssh命令) {
			throw '未找到 ssh 命令，无法连接远程服务器。'
		}
		# 注意不能带 -n（stdin 归 /dev/null）：帧通道就在 stdin 上；BatchMode 必带——否则免密失败时 ssh 会从帧通道里抢读密码
		$参数串 = '-p ' + $端口 + ' -o BatchMode=yes -o ConnectTimeout=10'
		foreach ($项 in $script:SSH密码选项) {
			$参数串 = $参数串 + ' "' + $项 + '"'
		}
		$参数串 = $参数串 + ' ' + $连接目标 + ' "' + $启动命令 + '"'
		$psi = New-Object System.Diagnostics.ProcessStartInfo
		# .cmd/.bat 包装的 ssh（某些环境用批处理包装）不能被 CreateProcess 直接启动，包一层 cmd /c
		if ($ssh命令.Source -match '\.(cmd|bat)$') {
			$psi.FileName = 'cmd.exe'
			$psi.Arguments = '/c ""' + $ssh命令.Source + '" ' + $参数串 + '"'
		} else {
			$psi.FileName = $ssh命令.Source
			$psi.Arguments = $参数串
		}
		$psi.UseShellExecute = $false
		$psi.RedirectStandardInput = $true
		$psi.RedirectStandardOutput = $true
		$psi.RedirectStandardError = $true
		$psi.CreateNoWindow = $true
		$进程 = [System.Diagnostics.Process]::Start($psi)
		$错误任务 = $进程.StandardError.ReadToEndAsync()
		# 牺牲行吸收 UTF-8 BOM 前导（.NET Framework 的 Process.StandardInput 属性首次访问即把 ef bb bf 写进管道，实测会贴在第一帧行首导致帧型匹配失败、整条帧流错位）：带换行的整行连 BOM 一起被远端帧循环当未知帧忽略，其后的真帧（BaseStream 字节直写）不受污染。Windows stdin 引导路径的同源问题由远端逐行剥前导解决（见 windows-stdin-bootstrap.ps1）。
		try {
			$进程.StandardInput.Write('预热行-吸收编码前导' + "`n")
			$进程.StandardInput.Flush()
		} catch {
			# 单连接纪律：会话尚未交还调用方就写失败时，连整棵 ssh 进程树一起清掉再抛，不留占远程会话名额的泄漏连接
			try { & taskkill /PID $进程.Id /T /F 2>&1 | Out-Null } catch { }
			throw
		}

		return [pscustomobject]@{
			进程 = $进程
			标准输入 = $进程.StandardInput
			标准输出 = $进程.StandardOutput
			错误任务 = $错误任务
		}
	}

	function 读取-会话探测 {
		param($会话)

		# 读到 PROBE_END 为止返回全部输出行；EOF 时也保留已读内容，供调用方显示服务器写在 stdout 的真实拒绝原因。
		$行 = New-Object System.Collections.Generic.List[string]
		while ($true) {
			$文本 = $会话.标准输出.ReadLine()
			if ($null -eq $文本) { return [pscustomobject]@{ 完成 = $false; 行 = $行.ToArray() } }
			$行.Add($文本)
			if ($文本 -match 'PROBE_END') { return [pscustomobject]@{ 完成 = $true; 行 = $行.ToArray() } }
		}
	}

	function 发送-会话帧文件 {
		param($会话, [string]$本地路径, [string]$远端名)
		$字节 = [System.IO.File]::ReadAllBytes($本地路径)
		$头 = [System.Text.Encoding]::UTF8.GetBytes("__FILE__`n" + $字节.Length + "`n" + [string]$远端名 + "`n")
		# 必须走 BaseStream 字节直写：StreamWriter.Write(byte[]) 会被强转 char[] 再按文本编码，二进制帧字节被改写、远端 head -c 永远等不齐
		$会话.标准输入.BaseStream.Write($头, 0, $头.Length)
		$会话.标准输入.BaseStream.Write($字节, 0, $字节.Length)
	}

	function 发送-会话命令帧 {
		param($会话, [string]$命令文本)
		$字节 = [System.Text.Encoding]::UTF8.GetBytes("__CMD__`n" + $命令文本 + "`n")
		$会话.标准输入.BaseStream.Write($字节, 0, $字节.Length)
	}

	function 发送-会话阶段 {
		param(
			$会话,
			$文件清单,
			[string]$运行命令,
			[scriptblock]$每行回调,
			[string]$交接目录,
			[string]$交接匹配
		)

		# 阶段文件逐帧送出 + RUN 帧后台起编排；随后启动上传器线程（消费供给的 .job 交接文件）并流式读输出到 __ORCH_EXIT__。
		# 写入次序严格互斥：阶段帧与 RUN 帧由本线程写完，上传器才启动（之后 stdin 只由它写），收尾停传后再送 __EXIT__。
		foreach ($文件 in $文件清单) {
			发送-会话帧文件 -会话 $会话 -本地路径 $文件.路径 -远端名 $文件.名
		}
		$运行帧 = [System.Text.Encoding]::UTF8.GetBytes("__RUN__`n" + $运行命令 + "`n")
		$会话.标准输入.BaseStream.Write($运行帧, 0, $运行帧.Length)
		$会话.标准输入.Flush()

		$上传器 = 启动-帧上传器 -会话 $会话 -扫描目录 $交接目录 -匹配模式 $交接匹配
		$编排退出码 = $null
		try {
			while ($true) {
				# 异步读 + 无输出看门狗：帧流错位或远端卡死时没有任何输出，同步 ReadLine 会永久挂起，这里 30 分钟无输出即带诊断中止
				$读取任务 = $会话.标准输出.ReadLineAsync()
				$静默累计毫秒 = 0
				while (-not $读取任务.Wait(1000)) {
					# 等待按 1 秒切片：每秒转出供给日志新行（本地下载/上传进度实时上屏）并补刷主输出缓冲（远端安静时没有新行触发刷出，上一段末行会滞留）
					$静默累计毫秒 += 1000
					if ($静默累计毫秒 -ge 1800000) {
						throw '单会话 30 分钟无任何输出（远端帧流可能已错位或编排卡死），放弃等待。'
					}
					转发-供给日志
					刷新-接管输出缓冲
				}
				$文本行 = $读取任务.Result
				if ($null -eq $文本行) { break }
				if ($文本行 -match '^__FRAME_TRUNCATED__') {
					# 占用类失败不中止（与 Windows 单会话路径同语义）：接收器已排干帧体，上传器换唯一名重试
					if ($文本行 -match 'being used by another process') {
						Write-Host ('[帧上传] 远端落盘目标被占用（将换唯一名重试，不中止会话）：' + $文本行)
					} else {
						$详情 = 取-会话诊断摘要 -会话 $会话 -标准输出 @()
						if ($详情 -match 'Disk quota exceeded') {
							throw ("远端用户存储配额已满，安装文件无法落盘：{0}`n{1}" -f $文本行, $详情)
						}
						throw ("远端帧文件接收或落盘失败：{0}`n{1}" -f $文本行, $详情)
					}
				}
				if ($文本行 -match '^__ORCH_EXIT__=(\d+)') {
					$编排退出码 = [int]$Matches[1]
					break
				}
				$净化 = 剥离-终端控制序列 $文本行
				if (-not (登记-竞速快照 $净化)) {
					Write-Host $净化
					if ($每行回调) { & $每行回调 $净化 }
				}
				推进-统一竞速汇报
			}
		} finally {
			# 先送 EXIT 再停上传器：上传器可能正在写遗留供给的大帧，先停会卡在等帧写完；EXIT 或随后的 stdin 关闭（EOF）都会让远端帧循环退出
			try {
				$退出帧 = [System.Text.Encoding]::UTF8.GetBytes("__EXIT__`n")
				$会话.标准输入.BaseStream.Write($退出帧, 0, $退出帧.Length)
				$会话.标准输入.Flush()
			} catch { }
			停止-帧上传器 $上传器
		}
		if ($null -eq $编排退出码) {
			throw '单会话执行异常：未收到编排退出码（会话提前中断）。'
		}
		if ($编排退出码 -ne 0) {
			throw ('接管编排执行失败，退出码: {0}' -f $编排退出码)
		}
	}

	function 转发-帧上传事件 {
		# 主线程读循环侧的取空转发：队列原子取走后逐条上屏（上传器线程自己不 Write-Host，runspace 宿主输出不可靠）
		while ($script:帧上传事件队列.Count -gt 0) {
			$事件 = $null
			try { $事件 = $script:帧上传事件队列[0]; $script:帧上传事件队列.RemoveAt(0) } catch { break }
			if ($null -ne $事件) { Write-Host ([string]$事件) }
		}
	}

	function 启动-帧上传器 {
		param($会话, [string]$扫描目录, [string]$匹配模式)

		# 上传器 = 独立 runspace 线程：消费本次运行的 race-supply-<提交号>-*.job 交接文件（供给下载完成后写入）并按“文件帧→命令帧”序送出；按提交号过滤，历史残留的交接文件（旧提交号大包）不碰，否则会被拖死。
		# 与主线程（读输出）双工占用同一会话：写 stdin 的只有本线程（阶段帧在它启动前已送完），无并发写入风险。
		# 事件经 $script:帧上传事件队列 交主线程上屏（开始/写毕/失败原因）；大帧 Write 在远端接收器消费前会合法阻塞（管道背压），事件行让等待可见而非静默。同一交接连续失败 5 次即丢弃并上报（数据文件保留），防坏交接无限重试；每次尝试用新的会话唯一落盘名。
		$运行空间 = [runspacefactory]::CreateRunspace()
		$运行空间.Open()
		$运行空间.SessionStateProxy.SetVariable('输入流', $会话.标准输入.BaseStream)
		$运行空间.SessionStateProxy.SetVariable('扫描目录', $扫描目录)
		$运行空间.SessionStateProxy.SetVariable('匹配模式', $匹配模式)
		$运行空间.SessionStateProxy.SetVariable('停止标志', $false)
		$运行空间.SessionStateProxy.SetVariable('事件队列', $script:帧上传事件队列)
		$ps = [powershell]::Create()
		$ps.Runspace = $运行空间
		[void]$ps.AddScript({
			# 空队列兜底：调用方未初始化事件队列时退化为本地丢弃（事件不可见但上传功能不受影响），绝不让上报路径炸死上传线程
			if ($null -eq $事件队列) { $事件队列 = New-Object System.Collections.ArrayList }
			$失败计数 = @{}
			while ($true) {
				if ((Get-Variable -Name 停止标志 -ValueOnly)) { break }
				Get-ChildItem -LiteralPath $扫描目录 -Filter $匹配模式 -ErrorAction SilentlyContinue | ForEach-Object {
					$交接路径 = $_.FullName
					try {
						$交接 = Get-Content -LiteralPath $交接路径 -Raw -Encoding UTF8 | ConvertFrom-Json
						$字节 = [System.IO.File]::ReadAllBytes([string]$交接.数据文件)
						# 会话唯一落盘名（2026-11-17 B 服务器实证教训）：共享固定名 LOCAL.zip.uploading 会被并发/卡死会话的同名落盘占用（being used by another process → Create 失败 → 帧失败）。与远端自下载的 .downloading-<PID> 同思路：落盘名插入 本进程PID-尝试序号，跨会话/跨重试天然不撞；改名命令里的原远端名同步替换（最终成品名不含 .uploading，不受影响），成品发布的原子性不变
						$尝试序 = 1
						if ($失败计数.ContainsKey($交接路径)) { $尝试序 = $失败计数[$交接路径] + 1 }
						$原远端名 = [string]$交接.远端名
						$落盘名 = $原远端名 -replace '\.uploading$', ('-u' + $PID + 'a' + $尝试序 + '.uploading')
						$完成命令 = ([string]$交接.完成命令).Replace($原远端名, $落盘名)
						[void]$事件队列.Add(('[帧上传] 开始上传 {0}（{1} 字节），经主会话帧通道送出…' -f $落盘名, $字节.Length))
						$头 = [System.Text.Encoding]::UTF8.GetBytes("__FILE__`n" + $字节.Length + "`n" + $落盘名 + "`n")
						$输入流.Write($头, 0, $头.Length)
						# 分块写 + 双观测（2026-11-17 排障：单次 207MB Write 全程黑箱，堵在本地→ssh 还是 ssh→远端无从分辨）：每 1MB 一块；单块 Write 耗时 ≥2 秒说明管道背压（ssh.exe 或远端消费不动），立即报数与等待秒数；每 3 秒报累计进度与瞬时速率。与远端 [帧接收器] 的已收字节对照即可精确定位堵点：本地已写涨而远端已收不涨=SSH 通道/远端消费问题；本地已写就停=本地 ssh.exe 不读 stdin
						$已写 = 0
						$上传起 = Get-Date
						$上次报 = $上传起
						$上次报字节 = 0
						while ($已写 -lt $字节.Length) {
							$本块 = [int][Math]::Min(1048576, $字节.Length - $已写)
							$写前 = Get-Date
							$输入流.Write($字节, $已写, $本块)
							$已写 += $本块
							$写耗 = ((Get-Date) - $写前).TotalSeconds
							if ($写耗 -ge 2) {
								[void]$事件队列.Add(('[帧上传] 管道背压：单块写入等待 {0:N1} 秒（已写 {1} / {2} 字节）——ssh 或远端消费缓慢' -f $写耗, $已写, $字节.Length))
							}
							$此刻 = Get-Date
							if (($此刻 - $上次报).TotalSeconds -ge 3) {
								$速率 = ($已写 - $上次报字节) / [Math]::Max(0.1, ($此刻 - $上次报).TotalSeconds) / 1MB
								[void]$事件队列.Add(('[帧上传] 已写 {0} / {1} 字节（{2:N1} MB/s）' -f $已写, $字节.Length, $速率))
								$上次报 = $此刻
								$上次报字节 = $已写
							}
						}
						$尾 = [System.Text.Encoding]::UTF8.GetBytes("__CMD__`n" + $完成命令 + "`n")
						$输入流.Write($尾, 0, $尾.Length)
						$输入流.Flush()
						Remove-Item -LiteralPath $交接路径 -Force
						# 缓存保护（2026-11-17 用户抓到回归）：数据文件可能是**稳定成品缓存**（race-supply-<提交号>-<包名>，跨连接复用的就是它），上传成功绝不删——旧 scp 方案上传后保留缓存，交接改造引入的无条件删除把 217MB 缓存删光，下次连接被迫从零重下。只删私有在途文件（名含 .downloading-，本就是一次性半成品）；成品名一律保留
						if ([string]$交接.数据文件 -match '\.downloading-') {
							Remove-Item -LiteralPath ([string]$交接.数据文件) -Force -ErrorAction SilentlyContinue
						}
						$失败计数.Remove($交接路径)
						[void]$事件队列.Add(('[帧上传] {0} 帧已写毕并交接改名命令（{1} 字节）。' -f $落盘名, $字节.Length))
					} catch {
						if (-not $失败计数.ContainsKey($交接路径)) { $失败计数[$交接路径] = 0 }
						$失败计数[$交接路径]++
						$原因 = ($_.Exception.Message -replace '\s+', ' ').Trim()
						if ($失败计数[$交接路径] -ge 5) {
							[void]$事件队列.Add(('[帧上传] 交接 {0} 连续失败 5 次，丢弃本次交接（数据文件保留，远程将继续自下载）：{1}' -f (Split-Path $交接路径 -Leaf), $原因))
							Remove-Item -LiteralPath $交接路径 -Force -ErrorAction SilentlyContinue
							$失败计数.Remove($交接路径)
						} else {
							[void]$事件队列.Add(('[帧上传] 上传失败（第 {0} 次，将换唯一落盘名重试）：{1}' -f $失败计数[$交接路径], $原因))
							Start-Sleep -Seconds 2
						}
					}
				}
				Start-Sleep -Milliseconds 500
			}
		})
		$句柄 = $ps.BeginInvoke()
		return @{ 运行空间 = $运行空间; PS = $ps; 句柄 = $句柄 }
	}

	function 停止-帧上传器 {
		param($上传器)
		if ($null -eq $上传器) { return }
		try { $上传器.运行空间.SessionStateProxy.SetVariable('停止标志', $true) } catch { }
		# 异步等待 + 超时强停：上传器可能正卡在大帧写入（遗留供给），阻塞式 EndInvoke 会把收尾拖死
		try {
			if (-not $上传器.句柄.AsyncWaitHandle.WaitOne(3000)) { $上传器.PS.Stop() }
		} catch { }
		try { $上传器.PS.Dispose() } catch { }
		try { $上传器.运行空间.Dispose() } catch { }
	}

	function 关闭-接管会话 {
		param($会话)
		# 不 Dispose 进程对象：调用方还靠 HasExited 判断会话是否可用（Dispose 后查询会抛异常）
		try { $会话.标准输入.Close() } catch { }
		try { if (-not $会话.进程.HasExited) { $会话.进程.Kill() } } catch { }
	}

	function 执行-接管编排 {
		param(
			[string]$远程登录目录,
			[string]$提交号,
			[string]$发布通道,
			[string]$安装脚本文本,
			[bool]$需要sysroot阶段,
			[bool]$需要保活阶段,
			[ValidateSet('部署', '移除')][string]$保活动作,
			$竞速上下文,
			[scriptblock]$每行回调,
		# 编排只走已建立的单会话；会话不可用时立即失败，不再另起离散上传。
		$会话
	)

		# 阶段文件经帧通道送入同一远程会话，依次执行 sysroot → 安装 → 原生补丁 → 保活 → 清理。任何退出路径（含失败）的远端阶段文件清理都由编排脚本的 EXIT trap 保证；单连接纪律：本地不再为失败清理另开 SSH 连接。
		$根目录 = $远程登录目录.TrimEnd('/', '\')
		$暂存目录 = if ($null -ne $竞速上下文) { $竞速上下文.暂存目录 } else { '' }
		$兼容性目录 = $根目录 + '/vscode-sysroot'
		$本地目录 = Join-Path $env:TEMP ('接管编排-{0}' -f ([guid]::NewGuid().ToString('N')))
		[void](New-Item -ItemType Directory -Path $本地目录 -Force)

		$上传清单 = New-Object System.Collections.Generic.List[string]
		$落盘 = {
			param($名字, $内容)
			$路径 = Join-Path $本地目录 $名字
			# Linux sh 脚本要求 LF 行尾且不得带 BOM，否则 shebang 与语法会出错
			[System.IO.File]::WriteAllText($路径, ($内容 -replace "`r`n", "`n"), [System.Text.UTF8Encoding]::new($false))
			[void]$上传清单.Add($路径)
		}

		try {
			& $落盘 'vsi-stage-orch.sh' (生成-接管编排脚本 -暂存目录 $暂存目录 -兼容性目录 $兼容性目录)
			if ($null -ne $安装脚本文本) {
				& $落盘 'vsi-stage-install.sh' $安装脚本文本
			}
			if ($需要sysroot阶段) {
				& $落盘 'vsi-stage-native.sh' ($script:脚本_原生组件补丁.Replace('__提交号__', $提交号).Replace('__发布通道__', $发布通道))
				# sysroot 素材走双端竞速：本地供给进程（竞速产物，断点续传多源下载）与远程自下载（部署脚本的取材阶段，多源断点续传）并行、先到先得，不再随批上传 bundle；地址列表两共，任一边能取到即可部署
				$取材行 = @(取-sysroot素材清单 | ForEach-Object { "start_fetch '{0}' {1}" -f $_.文件名, (($_.地址列表 | ForEach-Object { "'{0}'" -f $_ }) -join ' ') })
				$取材行 += ('wait_fetch {0} || exit 1' -f ((取-sysroot素材清单 | ForEach-Object { "'{0}'" -f $_.文件名 }) -join ' '))
				& $落盘 'vsi-stage-sysroot.sh' ($script:脚本_sysroot部署.Replace('__目录__', $兼容性目录).Replace('__竞速暂存目录__', $暂存目录).Replace('__取材阶段__', ($取材行 -join "`n")))
			}
			if ($需要保活阶段) {
				& $落盘 'vsi-stage-keepalive.sh' (构造-保活部署文本 -远程登录目录 $远程登录目录 -提交号 $提交号 -发布通道 $发布通道 -动作 $保活动作 -包装模板远程路径 ($根目录 + '/vsi-stage-wrapper.sh') -改名模板远程路径 ($根目录 + '/vsi-stage-renamer.js'))
				& $落盘 'vsi-stage-wrapper.sh' $script:脚本_服务保活包装
				& $落盘 'vsi-stage-renamer.js' $script:脚本_服务保活改名器
			}

			if ($null -eq $会话) { throw '单会话不可用（对象为空），编排已中止，不再回退离散上传。' }
			if ($会话.进程.HasExited) { throw ('单会话不可用（进程已退出，退出码 {0}），编排已中止。' -f $会话.进程.ExitCode) }
			# 单会话路径：阶段帧 + RUN 帧 + 供给交接帧 全走这一条连接，省掉独立上传/改名的每条连接开销。
			Write-Host '编排经单会话帧通道执行（全部阶段共用这一条连接）。'
			$帧清单 = @()
			foreach ($路径 in $上传清单) {
				$帧清单 += @{ 路径 = $路径; 名 = [System.IO.Path]::GetFileName($路径) }
			}
			发送-会话阶段 -会话 $会话 -文件清单 $帧清单 -运行命令 'sh vsi-stage-orch.sh' -每行回调 $每行回调 -交接目录 $env:TEMP -交接匹配 ('race-supply-{0}-*.job' -f $提交号)
		} finally {
			Remove-Item -LiteralPath $本地目录 -Recurse -Force -ErrorAction SilentlyContinue
			if ($null -ne $会话) {
				关闭-接管会话 $会话
			}
			# 失败清理不另开连接：阶段文件由远端编排的 EXIT trap 清；竞速暂存目录残留交给下次连接的预清理与 6 小时在途回收。旧兜底还会 rm -rf 整个暂存目录——并发连接可能正在往里传在途文件，整删本身就违反并发安全纪律，一并废除。
		}
	}

	function 初始化-竞速上下文-Windows单会话 {
		param(
			[string]$发布通道,
			[string]$提交号
		)

		# Windows 单会话模式的竞速上下文：无需探测登录目录与架构——远端脚本自行推算暂存目录；架构固定 win32-x64，PS2 老主机由调用方直接报错，ARM64 包由远端标记核对拒收。
		$架构标识 = 'win32-x64'
		$数据目录名 = if ($发布通道 -eq 'insider') { '.vscode-server-insiders' } else { '.vscode-server' }
		$服务端下载地址 = ('https://vscode.download.prss.microsoft.com/dbazure/download/{0}/{1}/vscode-server-{2}.zip' -f $发布通道, $提交号, $架构标识)
		$CLI下载地址 = 取-CLI下载地址 -发布通道 $发布通道 -提交号 $提交号 -架构标识 $架构标识
		$产物列表 = @(
			[pscustomobject]@{ 产物名 = 'CLI'; 下载地址列表 = @($CLI下载地址); 本地文件名 = ''; 远程包名 = 'LOCAL_CLI.zip'; 完成标记名 = ('LOCAL_CLI_DONE.{0}' -f $架构标识); 取消标记名 = 'LOCAL_CLI_CANCEL' }
			[pscustomobject]@{ 产物名 = '服务端'; 下载地址列表 = @($服务端下载地址); 本地文件名 = ''; 远程包名 = 'LOCAL.zip'; 完成标记名 = ('LOCAL_DONE.{0}' -f $架构标识); 取消标记名 = 'LOCAL_CANCEL' }
		)
		return [pscustomobject]@{
			暂存目录 = '{0}/race-{1}' -f $数据目录名, $提交号
			包扩展名 = '.zip'
			提交号 = $提交号
			分隔符 = '/'
			架构标识 = $架构标识
			产物列表 = $产物列表
		}
	}

	function 初始化-统一竞速汇报 {
		param([string[]]$产物列表)
		$状态 = @{}
		foreach ($产物名 in $产物列表) {
			# 已就绪 = 收到真实快照，而不是“尚未启动”的默认零值。否则初始化后的第一次时钟汇报会先于供给启动消息打印“已传 0 字节”。
			$状态[$产物名] = @{ 完成 = $false; 本地 = @{ 已下载 = 0L; 总长度 = 0L; 完成 = $false; 已就绪 = $false }; 远程 = @{ 已下载 = 0L; 总长度 = 0L; 完成 = $false; 已就绪 = $false } }
		}
		$script:统一竞速汇报 = @{ 活跃 = $true; 周期 = 1; 起始时刻 = Get-Date; 下次汇报时刻 = (Get-Date).AddSeconds(1); 状态 = $状态; 事件队列 = (New-Object System.Collections.ArrayList); 正在输出 = $false }
	}

	function 登记-竞速快照([string]$行) {
		if ($行.StartsWith('__VSI_EVENT__')) {
			# 重建/中断等事件只登记，不在这里输出；输出统一由 推进-统一竞速汇报 在共享时钟到达时完成。
			try {
				$事件 = $行.Substring(13) | ConvertFrom-Json
				if ($null -ne $script:统一竞速汇报) { [void]$script:统一竞速汇报.事件队列.Add($事件) }
			} catch { }
			return $true
		}
		if (-not $行.StartsWith('__VSI_SNAPSHOT__')) { return $false }
		if ($null -eq $script:统一竞速汇报) { return $true }
		try {
			$快照 = $行.Substring(16) | ConvertFrom-Json
			$产物名 = [string]$快照.产物
			$端 = [string]$快照.端
			if ($script:统一竞速汇报.状态.ContainsKey($产物名) -and $script:统一竞速汇报.状态[$产物名].ContainsKey($端)) {
				if ($快照.完成 -eq $true) {
					完成-竞速端点 $端 $产物名
					return $true
				}
				$script:统一竞速汇报.状态[$产物名][$端].已下载 = [long]$快照.已下载
				$script:统一竞速汇报.状态[$产物名][$端].总长度 = [long]$快照.总长度
				$script:统一竞速汇报.状态[$产物名][$端].已就绪 = $true
			}
		} catch { }
		return $true
	}

	function 完成-竞速产物([string]$产物名) {
		if ($null -ne $script:统一竞速汇报 -and $script:统一竞速汇报.状态.ContainsKey($产物名)) {
			$script:统一竞速汇报.状态[$产物名].完成 = $true
		}
	}
	function 完成-竞速端点([string]$端, [string]$产物名) {
		if ($null -ne $script:统一竞速汇报 -and $script:统一竞速汇报.状态.ContainsKey($产物名)) {
			$script:统一竞速汇报.状态[$产物名][$端].完成 = $true
		}
	}

	function 推进-统一竞速汇报 {
		转发-帧上传事件
		if ($null -eq $script:统一竞速汇报 -or -not $script:统一竞速汇报.活跃 -or $script:统一竞速汇报.正在输出 -or (Get-Date) -lt $script:统一竞速汇报.下次汇报时刻) { return }
		# 先抢占本次周期边界：打印过程可能触发转发回调，若到末尾才更新“下次汇报时刻”，重入会把同一批快照再打印一次。
		$script:统一竞速汇报.正在输出 = $true
		try {
			$周期 = $script:统一竞速汇报.周期
			$script:统一竞速汇报.下次汇报时刻 = (Get-Date).AddSeconds($周期)
			# 唯一输出点：本次周期内收到的重建/中断事件与四端进度一起提交，任何下载器都不得在此之外直接输出周期日志。
			$本周期事件 = @($script:统一竞速汇报.事件队列.ToArray())
			$script:统一竞速汇报.事件队列.Clear()
			foreach ($事件 in $本周期事件) {
				if (-not [string]::IsNullOrWhiteSpace([string]$事件.文本)) { Write-Host ([string]$事件.文本) }
			}
			$意见 = @()
			$已用秒 = ((Get-Date) - $script:统一竞速汇报.起始时刻).TotalSeconds
			foreach ($产物名 in @('CLI', '服务端')) {
			if (-not $script:统一竞速汇报.状态.ContainsKey($产物名)) { continue }
			$产物状态 = $script:统一竞速汇报.状态[$产物名]
			if ($产物状态.完成) { continue }
			foreach ($端 in @('本地', '远程')) {
				$快照 = $产物状态[$端]
				if ($快照.完成 -or -not $快照.已就绪) { continue }
				$标签 = if ($端 -eq '本地') { '本地供给' } else { '远程自下载' }
				$句式 = if ($端 -eq '本地') { '本地下载进度' } else { '远程下载进度' }
				if ($快照.总长度 -gt 0) {
					$百分比 = [Math]::Round($快照.已下载 * 100.0 / $快照.总长度, 1)
					Write-Host ('[{0}-{1}] {2}：{3} / {4} 字节（{5}%）' -f $标签, $产物名, $句式, $快照.已下载, $快照.总长度, $百分比)
				} else {
					Write-Host ('[{0}-{1}] {2}：已传 {3} 字节' -f $标签, $产物名, $句式, $快照.已下载)
				}
			}
				$已下载 = [Math]::Max([long]$产物状态.本地.已下载, [long]$产物状态.远程.已下载)
				$总长度 = [Math]::Max([long]$产物状态.本地.总长度, [long]$产物状态.远程.总长度)
				if ($总长度 -gt 0 -and $已下载 -gt 0 -and (($总长度 - $已下载) * $已用秒 * 2 -lt $周期 * ($周期 - 1) * $已下载)) { $意见 += -1 } else { $意见 += 1 }
			}
			if ($意见.Count -eq 0) { $script:统一竞速汇报.活跃 = $false; return }
			# 只由本调度器推进周期；各下载器不再维护可见汇报周期，事件也不重置时钟。下次汇报时刻已在输出前占用，避免重入重复打印。
			if ($意见 -contains 1) { $script:统一竞速汇报.周期++ } elseif (@($意见 | Where-Object { $_ -ne -1 }).Count -eq 0) { $script:统一竞速汇报.周期 = [Math]::Max(1, $script:统一竞速汇报.周期 - 1) }
		} finally {
			$script:统一竞速汇报.正在输出 = $false
		}
	}

	function 新建-供给回调 {
		param(
			[pscustomobject]$竞速上下文,
			[string]$系统类型,
			[switch]$批处理
		)

		# 预备完成后 CLI 与服务端同时交给组合协调器；产物各自判胜、各自停止，另一产物继续下载。
		# -批处理（Windows -R 供给路径）：供给已在连接前启动，远端预备标记不再触发重复启动；下载与远端官方源下载并行，交付后才经转发供给。
		$供给容器 = New-Object System.Collections.ArrayList
		$已启动产物 = New-Object 'System.Collections.Generic.HashSet[string]'
		$调度状态 = @{ 已结束 = $false }
		$启动动作 = ${function:启动-本地竞速供给}
		$停止动作 = ${function:停止-供给进程树}
		$停止产物动作 = ${function:停止-指定产物供给}
		$初始化汇报动作 = ${function:初始化-统一竞速汇报}
		$完成汇报动作 = ${function:完成-竞速产物}
		$回调 = {
			param($行)
			if ((-not $批处理) -and (-not $调度状态.已结束) -and $行 -match '^__接管预备完成__(.*)$') {
				$待装列表 = @($Matches[1] -split '\s+' | Where-Object { $_ })
				& $初始化汇报动作 -产物列表 $待装列表
				$待装上下文 = [pscustomobject]@{
					暂存目录 = $竞速上下文.暂存目录; 包扩展名 = $竞速上下文.包扩展名; 提交号 = $竞速上下文.提交号; 分隔符 = $竞速上下文.分隔符; 架构标识 = $竞速上下文.架构标识
					产物列表 = @($竞速上下文.产物列表 | Where-Object { ($待装列表 -contains $_.产物名) -and -not $已启动产物.Contains($_.产物名) })
				}
				foreach ($单个 in (& $启动动作 -竞速上下文 $待装上下文 -系统类型 $系统类型)) { [void]$供给容器.Add($单个) }
				foreach ($产物 in $待装上下文.产物列表) {
					[void]$已启动产物.Add([string]$产物.产物名)
				}
			}
			if ($行 -match '竞速获胜|本轮零下载') {
				$调度状态.已结束 = $true
				& $停止动作 -供给 @($供给容器.ToArray())
			}
			if (-not $调度状态.已结束 -and $行 -match '竞速决出：(?<产物>[^\s]+?)\s*由(?<获胜方>远程自下载|本地供给)获胜') {
				& $完成汇报动作 $Matches['产物']
				if ($Matches['获胜方'] -eq '远程自下载') { & $停止产物动作 -供给 @($供给容器.ToArray()) -产物名 $Matches['产物'] }
			}
		}.GetNewClosure()
		return [pscustomobject]@{ 回调 = $回调; 供给容器 = $供给容器 }
	}

	function 收集-供给交接表 {
		param([pscustomobject]$竞速上下文, [hashtable]$供给表)

		# 连接建立前只收已有的交接；监听器运行后继续由后台线程接收新交接，不再等待供给终局。
		# 缓存纪律：消费 .job 后只删名含 .downloading- 的私有在途数据文件，稳定成品缓存保留跨连接复用。
		$模式 = 'race-supply-{0}-*.job' -f $竞速上下文.提交号
		foreach ($交接文件 in @(Get-ChildItem -LiteralPath $env:TEMP -Filter $模式 -ErrorAction SilentlyContinue)) {
			try {
				$交接 = Get-Content -LiteralPath $交接文件.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
				if ($交接.错误) {
					$供给表[[string]$交接.远端名] = $false
					Remove-Item -LiteralPath $交接文件.FullName -Force -ErrorAction SilentlyContinue
					continue
				}
				$数据文件 = [string]$交接.数据文件
				if (-not (Test-Path -LiteralPath $数据文件)) { throw '数据文件不存在' }
				$包名 = ([string]$交接.远端名) -replace '\.uploading$', ''
				$供给表[$包名] = $数据文件
				Write-Host ('[单会话] 供给就绪：{0}（{1} 字节）' -f $包名, (Get-Item -LiteralPath $数据文件).Length)
				Remove-Item -LiteralPath $交接文件.FullName -Force -ErrorAction SilentlyContinue
				if ($数据文件 -match '\.downloading-') { Remove-Item -LiteralPath $数据文件 -Force -ErrorAction SilentlyContinue }
			} catch { Write-Host ('[单会话] 交接文件读取失败（该包交远程自下载，不中止）：{0}：{1}' -f $交接文件.Name, $_.Exception.Message) }
		}
	}

	function 启动-本地HTTP供给 {
		param([hashtable]$供给表, [string]$提交号)

		# 本地 HTTP 供给监听器（仅回环 127.0.0.1）：后台线程持续扫描新交接，包一旦下载完整立即开放；远端可在本地继续下载时同时从官方源下载。
		# 远端经 ssh -R 转发通道拉 http://127.0.0.1:<远端端口>/<包名>，数据走 direct-tcpip 通道，避开 exec stdin 的关流前写窗口缺陷。
		# 端口由系统分配；监听失败返回 $null，调用方降级为仅远程自下载。
		$端口 = 0
		try {
			$占位 = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
			$占位.Start()
			$端口 = ([System.Net.IPEndPoint]$占位.LocalEndpoint).Port
			$占位.Stop()
		} catch { return $null }
		$监听 = New-Object System.Net.HttpListener
		try {
			$监听.Prefixes.Add(('http://127.0.0.1:{0}/' -f $端口))
			$监听.Start()
		} catch {
			try { $监听.Close() } catch { }
			return $null
		}
		# 供给表跨主线程与 runspace 共享，套同步包装防并发读写；必须在这里而不是别处（曾误插进 启动-帧上传器，那里没有供给表，Synchronized($null) 当场炸）
		$供给表 = [hashtable]::Synchronized($供给表)
		$运行空间 = [runspacefactory]::CreateRunspace()
		$运行空间.Open()
		$运行空间.SessionStateProxy.SetVariable('监听器', $监听)
		$运行空间.SessionStateProxy.SetVariable('供给表', $供给表)
		$运行空间.SessionStateProxy.SetVariable('事件队列', $script:帧上传事件队列)
		$运行空间.SessionStateProxy.SetVariable('扫描目录', $env:TEMP)
		$运行空间.SessionStateProxy.SetVariable('匹配模式', ('race-supply-{0}-*.job' -f $提交号))
		$ps = [powershell]::Create()
		$ps.Runspace = $运行空间
		[void]$ps.AddScript({
			if ($null -eq $事件队列) { $事件队列 = New-Object System.Collections.ArrayList }
			while ($true) {
				foreach ($交接文件 in @(Get-ChildItem -LiteralPath $扫描目录 -Filter $匹配模式 -ErrorAction SilentlyContinue)) {
					try {
						$交接 = Get-Content -LiteralPath $交接文件.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
						if ($交接.错误) {
							$供给表[[string]$交接.远端名] = $false
							Remove-Item -LiteralPath $交接文件.FullName -Force -ErrorAction SilentlyContinue
							continue
						}
						$数据文件 = [string]$交接.数据文件
						if (-not (Test-Path -LiteralPath $数据文件)) { throw '数据文件不存在' }
						$包名 = ([string]$交接.远端名) -replace '\.uploading$', ''
						$供给表[$包名] = $数据文件
						[void]$事件队列.Add(('[单会话] 供给就绪：{0}（{1} 字节）' -f $包名, (Get-Item -LiteralPath $数据文件).Length))
						Remove-Item -LiteralPath $交接文件.FullName -Force -ErrorAction SilentlyContinue
						if ($数据文件 -match '\.downloading-') { Remove-Item -LiteralPath $数据文件 -Force -ErrorAction SilentlyContinue }
					} catch { [void]$事件队列.Add(('[单会话] 交接读取失败，等待重试：{0}' -f $_.Exception.Message)) }
				}
				$ctx = $null
				try { $ctx = $监听器.GetContext() } catch { break }   # 停止时 Close 会打断阻塞中的 GetContext
				try {
					$包名 = $ctx.Request.Url.AbsolutePath.TrimStart('/')
					if (-not $供给表.ContainsKey($包名)) {
						$ctx.Response.StatusCode = 404
						$ctx.Response.Close()
						continue
					}
					if ($供给表[$包名] -is [bool]) {
						$ctx.Response.StatusCode = 410
						$ctx.Response.Close()
						continue
					}
					$路径 = [string]$供给表[$包名]
					try { $流 = [System.IO.File]::OpenRead($路径) } catch {
						[void]$事件队列.Add(('[单会话] HTTP 供给打开文件失败：包={0} 路径=[{1}] 类型={2} 异常={3}' -f $包名, $路径, $(if ($null -eq $路径) { '<null>' } else { $路径.GetType().FullName }), $_.Exception.ToString()))
						throw
					}
					try {
						$总长 = $流.Length
						if ($ctx.Request.HttpMethod -eq 'HEAD') {
							$ctx.Response.StatusCode = 200
							$ctx.Response.ContentLength64 = $总长
							$ctx.Response.Close()
							continue
						}
						$起点 = [long]0
						$范围头 = $ctx.Request.Headers['Range']
						if ($范围头 -match '^bytes=(\d+)-') {
							$起点 = [long]$Matches[1]
							if ($起点 -ge $总长) {
								# 416：续传点已达/超文件尾（远端判完整），带 Content-Range 告知真实长度
								$ctx.Response.StatusCode = 416
								$ctx.Response.Headers.Add('Content-Range', ('bytes */{0}' -f $总长))
								$ctx.Response.Close()
								continue
							}
							$ctx.Response.StatusCode = 206
							$ctx.Response.Headers.Add('Content-Range', ('bytes {0}-{1}/{2}' -f $起点, ($总长 - 1), $总长))
							$ctx.Response.ContentLength64 = $总长 - $起点
							[void]$流.Seek($起点, [System.IO.SeekOrigin]::Begin)
						} else {
							$ctx.Response.StatusCode = 200
							$ctx.Response.ContentLength64 = $总长
						}
						$ctx.Response.ContentType = 'application/octet-stream'
						$缓冲 = New-Object byte[] 65536
						$已发 = [long]0
						while ($true) {
							$n = $流.Read($缓冲, 0, $缓冲.Length)
							if ($n -le 0) { break }
							$ctx.Response.OutputStream.Write($缓冲, 0, $n)
							$已发 += $n
						}
						$ctx.Response.Close()
						[void]$事件队列.Add(('[本地供给] {0} 供给完成（{1} 字节）。' -f $包名, $已发))
					} finally {
						$流.Dispose()
					}
				} catch {
					# 单请求失败（远端中断/连接重置）不杀监听器：远端断点续传会带 Range 重来
					try { $ctx.Response.Abort() } catch { }
				}
			}
		})
		$句柄 = $ps.BeginInvoke()
		return @{ 监听器 = $监听; 运行空间 = $运行空间; PS = $ps; 句柄 = $句柄; 端口 = $端口 }
	}

	function 停止-本地HTTP供给 {
		param($供给器)
		if ($null -eq $供给器) { return }
		# 先关监听打断阻塞中的 GetContext，再短等线程收尾；弃管不阻碍进程退出（runspace 线程是后台线程）
		try { $供给器.监听器.Stop() } catch { }
		try { $供给器.监听器.Close() } catch { }
		try { if (-not $供给器.句柄.AsyncWaitHandle.WaitOne(3000)) { $供给器.PS.Stop() } } catch { }
		try { $供给器.PS.Dispose() } catch { }
		try { $供给器.运行空间.Dispose() } catch { }
	}

	function 执行-Windows单会话安装 {
		param(
			[string]$连接目标,
			[int]$端口,
			[string]$脚本文本,
			[pscustomobject]$竞速上下文
		)

		# Windows 单会话全流程（第六轮重构：-R 转发供给）：一条 ssh 全包——载荷（安装脚本 gzip+base64 嵌进引导）走 stdin 写完即关流（≤2MB 安全窗口），安装包经 **-R 远程端口转发 + 本地 HTTP 供给** 由远端从 127.0.0.1 拉取（direct-tcpip 通道，与 scp 同路径）。
		# 为什么不再走 stdin 帧通道：Win32-OpenSSH exec 会话的 stdin 数据只在关流后整体送达，关流前可写上限约 2MB（2026-11-17 实测：2MB+关流 PASS、4MB 起 Write 永久阻塞），217MB 安装包"写完再关流"是死锁；边跑边发则远端永远收不到。转发通道实证 8MB 0.5s 哈希一致。
		# 时序：本地供给启动但不等待终局 → 起回环 HTTP 监听 → ssh -R 连接 → 远端官方源下载与本地供给同时运行，任一先完成即停止另一方。
		# argv 只放固定极小的 stdin 引导（private\windows-stdin-bootstrap.ps1）的 EncodedCommand，命令行长度与安装脚本大小解耦（旧双重 base64 进 argv 曾达 37950 > 32767 上限致 ssh 拒绝启动）。
		# 引导自带 PS2 版本门：命中打 __PS2__ 标记，调用方直接报错；返回 '完成' 或 'PS2'。

		# ===== 1. 本地供给启动（探针已报待装产物；供给只下载到本地缓存，零连接，不阻塞连接建立）=====
		$待装名 = $script:探测待装产物
		if ($null -eq $待装名) { $待装名 = @('CLI', '服务端') }   # 探针未报待装清单：保守按双产物供给
		$批供给容器 = New-Object System.Collections.ArrayList
		$待装上下文 = [pscustomobject]@{
			暂存目录 = $竞速上下文.暂存目录; 包扩展名 = $竞速上下文.包扩展名; 提交号 = $竞速上下文.提交号; 分隔符 = $竞速上下文.分隔符; 架构标识 = $竞速上下文.架构标识
			产物列表 = @($竞速上下文.产物列表 | Where-Object { $待装名 -contains $_.产物名 })
		}
		if ($待装上下文.产物列表.Count -gt 0) {
			初始化-统一竞速汇报 -产物列表 @($待装上下文.产物列表 | ForEach-Object { $_.产物名 })
			foreach ($单个 in (启动-本地竞速供给 -竞速上下文 $待装上下文 -系统类型 'Windows')) { [void]$批供给容器.Add($单个) }
		}
		$供给表 = @{}
		收集-供给交接表 -竞速上下文 $竞速上下文 -供给表 $供给表

		# ===== 2. 回环 HTTP 供给监听始终启动，包在后台就绪后自动开放 =====
		$供给器 = 启动-本地HTTP供给 -供给表 $供给表 -提交号 $竞速上下文.提交号
		if ($null -eq $供给器) {
			Write-Host '[单会话] 本地 HTTP 供给监听启动失败（端口占用/权限），本轮降级为仅远程自下载。'
		} else {
			Write-Host ('[单会话] 本地 HTTP 供给已就绪（127.0.0.1:{0}），本地包下载期间将自动接入。' -f $供给器.端口)
		}

		# ===== 3. 固定引导（argv 唯一随模板增长的部件，长度守卫）=====
		$固定引导码 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($script:脚本_stdin引导))
		if ($固定引导码.Length -gt 8000) {
			throw ('stdin 固定引导过长（EncodedCommand {0} 字符 > 8000），请精简 private\windows-stdin-bootstrap.ps1；它的长度直接决定 argv 占用，必须远小于命令行上限 32767。' -f $固定引导码.Length)
		}
		# 守卫文件压缩成载荷：引导把它写到远端临时目录与安装脚本同目录，$PSScriptRoot 可直接引用（不随重试变化，只压一次）
		$守卫正文 = (Get-Content -Path (Join-Path $script:模块根目录 'private\ssh-pipe-guard.ps1') -Raw -Encoding UTF8)
		$守卫压缩流 = New-Object System.IO.MemoryStream
		$守卫压缩器 = New-Object System.IO.Compression.GZipStream($守卫压缩流, [System.IO.Compression.CompressionMode]::Compress)
		$守卫字节 = [System.Text.Encoding]::UTF8.GetBytes($守卫正文)
		$守卫压缩器.Write($守卫字节, 0, $守卫字节.Length)
		$守卫压缩器.Close()
		$守卫载荷 = [Convert]::ToBase64String($守卫压缩流.ToArray())

		$回调包 = 新建-供给回调 -竞速上下文 $竞速上下文 -系统类型 'Windows' -批处理
		$script:单会话PS2标记 = $false
		$内部回调 = $回调包.回调
		$检测回调 = {
			param($行)
			if ($行 -match '__PS2__') { $script:单会话PS2标记 = $true }
			& $内部回调 $行
		}
		try {
			$命令行 = 'powershell -NoProfile -EncodedCommand {0}' -f $固定引导码
			# 重试上限 3：stdin 通道瞬时故障重试 + 转发端口撞占换端口重试（ExitOnForwardFailure 让撞占立即失败而非静默降级）
			$尝试上限 = 3
			for ($轮次 = 1; $轮次 -le $尝试上限; $轮次++) {
				$远端端口 = Get-Random -Minimum 20000 -Maximum 60000
				$供给地址 = ''
				$供给包列表 = ''
				$转发选项 = ''
				if ($null -ne $供给器) {
					$供给地址 = 'http://127.0.0.1:{0}' -f $远端端口
					$供给包列表 = 'LOCAL.zip LOCAL_CLI.zip'
					$转发选项 = '-o ExitOnForwardFailure=yes -R 127.0.0.1:{0}:127.0.0.1:{1}' -f $远端端口, $供给器.端口
				}
				# 供给地址占位符替换后再压缩（地址随远端端口每轮可变）；去整行注释与空行减小载荷
				$本轮文本 = $脚本文本.Replace('__供给地址__', $供给地址).Replace('__供给包列表__', $供给包列表)
				$精简正文 = (($本轮文本 -split "`r?`n") | Where-Object { $_ -notmatch '^\s*#' -and $_.Trim() -ne '' }) -join "`n"
				$压缩流 = New-Object System.IO.MemoryStream
				$压缩器 = New-Object System.IO.Compression.GZipStream($压缩流, [System.IO.Compression.CompressionMode]::Compress)
				$正文字节 = [System.Text.Encoding]::UTF8.GetBytes($精简正文)
				$压缩器.Write($正文字节, 0, $正文字节.Length)
				$压缩器.Close()
				$载荷 = [Convert]::ToBase64String($压缩流.ToArray())
				$引导脚本 = $script:脚本_单会话引导.Replace('__载荷__', $载荷).Replace('__守卫载荷__', $守卫载荷)
				$引导码 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($引导脚本))
				Write-Host ('[单会话] 引导码 {0} 字符走标准输入（写完即关流）；argv 固定引导 {1} 字符；供给地址 [{2}]。' -f $引导码.Length, $固定引导码.Length, $供给地址)
				try {
					执行-SSH命令带标准输入 -连接目标 $连接目标 -端口 $端口 -命令文本 $命令行 -标准输入文本 $引导码 -超时秒 240 -每行回调 $检测回调 -转发选项 $转发选项
					break
				} catch {
					$错文 = $_.Exception.Message
					if ($错文 -match 'port forwarding failed' -and $轮次 -lt $尝试上限) {
						Write-Host ('[单会话] 远端转发端口 {0} 撞占（第 {1} 次尝试），换端口重试。' -f $远端端口, $轮次)
						continue
					}
					if ($错文 -notmatch '^\[stdin(超时|通道中断)\]') { throw }
					if ($轮次 -ge $尝试上限) { throw }
					Write-Host ('[单会话] 标准输入通道中断（第 {0} 次尝试），重试第 {1} 次。{2}' -f $轮次, ($轮次 + 1), $错文)
					$script:单会话PS2标记 = $false
				}
			}
		} finally {
			停止-本地HTTP供给 $供给器
			等待-供给进程并回收日志 -供给 @($批供给容器.ToArray())
		}
		if ($script:单会话PS2标记) { return 'PS2' }
		return '完成'
	}

	# ===== 主流程 =====

	$ErrorActionPreference = 'Stop'
	$本地信息 = 取-本地VSCode信息 -指定版本 $本地版本

	# 裸 IP/主机名不允许回退本机用户名：先从 ~/.ssh/config 反查该主机对应的账户与端口。若用户已内嵌账户（如 user@host）或显式给了 -远程账户，则以用户输入为准
	$SSH配置信息 = 取-SSH配置中的连接信息 -主机 $远程主机 -用户指定端口 $SSH端口
	if ([string]::IsNullOrWhiteSpace($远程账户) -and $远程主机 -notmatch '@' -and $SSH配置信息.用户 -ne '') {
		Write-Host ('已从 ~/.ssh/config 解析到该主机的登录账户: {0}' -f $SSH配置信息.用户)
		$远程账户 = $SSH配置信息.用户
	}

	if ($SSH端口 -eq 0) {
		$SSH端口 = if ($SSH配置信息.端口 -gt 0) { $SSH配置信息.端口 } else { 22 }
		Write-Host ('使用 SSH 端口: {0}' -f $SSH端口)
	}

	$连接目标 = 取-SSH连接目标 -主机 $远程主机 -账户 $远程账户
	# ===== 本地孤儿会话清理：断线/失败的连接留下的 ssh/scp/cmd 孤儿（父进程已死）仍持有远程会话，是远端僵尸会话的源头；只清引用本主机、本 Windows 会话且父进程已死的，活动连接（父进程存活）与其它登录会话一概不碰
	$本会话ID = [int](Get-Process -Id $PID).SessionId
	try {
		$孤儿数 = 0
		foreach ($候 in @(Get-CimInstance Win32_Process -Filter "Name = 'ssh.exe' or Name = 'scp.exe' or Name = 'cmd.exe'" -ErrorAction SilentlyContinue)) {
			if ($候.CommandLine -notmatch [regex]::Escape($远程主机)) { continue }
			if ($null -ne $候.SessionId -and [int]$候.SessionId -ne $本会话ID) { continue }
			if ($null -ne (Get-Process -Id $候.ParentProcessId -ErrorAction SilentlyContinue)) { continue }
			try { Stop-Process -Id $候.ProcessId -Force -ErrorAction Stop; $孤儿数++ } catch { }
		}
		if ($孤儿数 -gt 0) {
			Write-Output ('已清理本地孤儿连接进程 {0} 个（断线残留，仍持有远程会话）。' -f $孤儿数)
		}
	} catch { }
	# ===== 孤儿本地供给进程清理：连接被取消/超时时主模块直接死，走不到 taskkill 收尾，本地供给子进程就成了孤儿（实测存活 34 分钟）。它会把整个包下完并死握共用缓存文件：实测同时连接的新供给进程被堵八分钟、刷六条「文件被占用」中断。判据与上下两段清理同纪律：命令行带 local-supply.ps1 特征 + 直系父进程已死 + 仅限本 Windows 登录会话，父进程在侧（活的供给进程）与其它会话一概不碰。子进程自带的「父死即自终止」是第一道防线，这里清掉的是升级前就已遗留的旧孤儿（它们不知道看护规则）。
	try {
		$供给孤儿数 = 0
		foreach ($候 in @(Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction SilentlyContinue)) {
			if ($候.CommandLine -notmatch 'local-supply\.ps1') { continue }
			if ($null -ne $候.SessionId -and [int]$候.SessionId -ne $本会话ID) { continue }
			if ($候.ProcessId -eq $PID) { continue }
			if ($null -ne (Get-Process -Id $候.ParentProcessId -ErrorAction SilentlyContinue)) { continue }
			& taskkill /PID $候.ProcessId /T /F 2>&1 | Out-Null
			$供给孤儿数++
		}
		if ($供给孤儿数 -gt 0) {
			Write-Output ('已清理孤儿本地供给进程 {0} 个（断线连接遗留，正占用共用缓存文件并白吃带宽）。' -f $供给孤儿数)
		}
	} catch { }
	# ===== 死安装终端清理：Remote-SSH 在隐藏终端里跑安装脚本，连接超时放弃/窗口异常后终端的 pty 宿主先死，cmd（连带内层 cmd 与 ssh 子树）成为孤儿挂在死管道上——仍占控制台会话、仍握着已放弃的远程会话隧道，残留累积会拖垮后续连接的输出投递（实测同窗口残留累积后新连接的安装命令根本不被执行、终端一个字节都不上屏）。判据三重全满足才杀：①命令行带安装终端特征（vscode-linux-multi-line-command）；②仅限本 Windows 会话内的候选；③直系父进程已死且向上 8 代祖先链找不到任何存活终端宿主。宿主名单必须含 VS Code 窗口/pty 宿主进程（^Code/VSCodium）：实测存活终端的进程链是 cmd ← Code(pty宿主) ← Code(窗口)，conhost/OpenConsole 是旁挂兄弟而非祖先，旧判据只认 conhost 会把一切存活安装终端（含其它窗口正在跑的）误判成孤儿整树杀掉、对方窗口弹“终端进程已终止”；现在凡有存活宿主或存活父进程在侧的一概不碰，只有窗口已亡的无主孤儿才清。
	try {
		$进程快照 = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
		$按Pid索引 = @{}
		foreach ($项 in $进程快照) { $按Pid索引[[int]$项.ProcessId] = $项 }
		$死终端数 = 0
		foreach ($候 in $进程快照) {
			if ($候.Name -ne 'cmd.exe') { continue }
			if ($候.CommandLine -notmatch 'vscode-linux-multi-line-command') { continue }
			if ($null -ne $候.SessionId -and [int]$候.SessionId -ne $本会话ID) { continue }
			if ($null -ne (Get-Process -Id $候.ParentProcessId -ErrorAction SilentlyContinue)) { continue }
			$宿主存活 = $false
			$游标 = $候
			for ($代 = 0; $代 -lt 8; $代++) {
				if ($null -eq $游标.ParentProcessId -or [int]$游标.ParentProcessId -le 4) { break }
				if (-not $按Pid索引.ContainsKey([int]$游标.ParentProcessId)) { break }
				$游标 = $按Pid索引[[int]$游标.ParentProcessId]
				if ($游标.Name -match 'OpenConsole|conhost|winpty-agent|VSCodium|^Code') { $宿主存活 = $true; break }
			}
			if ($宿主存活) { continue }
			& taskkill /PID $候.ProcessId /T /F 2>&1 | Out-Null
			$死终端数++
		}
		if ($死终端数 -gt 0) {
			Write-Output ('已清理死安装终端进程树 {0} 棵（超时放弃的残留，占据会话并拖慢后续连接）。' -f $死终端数)
		}
	} catch { }
	
	# 认证与环境试探合并：免密主机一次连接拿到全部环境信息；需密码主机在密码注入后的第一次连接拿到
	# 竞速暂存的预清理+预建随环境探测同一条连接完成（残留标记与完整包清掉、目录建好）：必须早于本地供给启动（防残包被误当完整包），又不值得独占一条连接。sh -c 包装让命令只在 POSIX 端生效（cmd/PowerShell 下是无害噪声），$HOME 即登录目录，单引号避开 PS 5.1 传参剥双引号的坑。
	# **绝不 rm -rf 整目录**：暂存目录名只按提交号、不带连接唯一性，另一条并发连接可能正在往同一目录上传 <包名>.uploading，或在写 <包名>.downloading-<PID>（远端自下载的私有在途名），整删会让它们的改名发布步骤报「在途文件不在」而白白失去供给（Windows 侧实测已发生）。只清非在途项，在途文件留给收尾清理按 6 小时龄回收。
	$竞速数据目录名 = if ($本地信息.发布通道 -eq 'insider') { '.vscode-server-insiders' } else { '.vscode-server' }
	$竞速预备命令 = "sh -c 'D=`$HOME/{0}/race-{1}; mkdir -p `$D; for f in `$D/*; do [ -e `$f ] || continue; case `$f in *.uploading) continue;; *.downloading-*) continue;; esac; rm -rf `$f; done; exit 0'" -f $竞速数据目录名, $本地信息.提交号
	# 扩展只走单会话：Linux 用 sh 引导，Windows 用 powershell -EncodedCommand 引导（脚本经 stdin）；建立、探测或报告任一环节失败都直接报错，不回退离散流程。
	$接管会话 = $null
	# 平台自动判定：先按 Linux 建单会话；若引导失败（如对端实为 Windows、没有 sh/base64），稍后按 Windows 引导回执自动回退，不再读取 remote.SSH.remotePlatform 等手动设置。
	try {
		$接管会话 = 建立-接管会话 -连接目标 $连接目标 -端口 $SSH端口 -预备命令 $竞速预备命令
	} catch {
		# 会话建立失败：若为 Windows 回执则走 Windows 流程，否则原样抛出保留 ssh 真实错误。
		if (-not (执行-Windows平台探测 -连接目标 $连接目标 -端口 $SSH端口 -发布通道 $本地信息.发布通道 -提交号 $本地信息.提交号)) { throw }
	}
	$环境 = $null
	if ($null -ne $接管会话) {
		try {
			$环境 = 初始化-SSH会话 -会话 $接管会话
		} catch {
			# Linux 单会话建立或探测失败：若对方实际是 Windows（没有 sh/base64、PowerShell 不支持 &&），按其引导回执自动改走 Windows 单会话，不再依赖任何平台设置。
			# 单连接纪律：探测新平台前先关掉失败的旧会话，任何时刻不并存两条连接（旧会话可能仍活着占远程会话名额）。
			if ($null -ne $接管会话) {
				try { 关闭-接管会话 $接管会话 } catch { }
				$接管会话 = $null
			}
			$回退标记 = 执行-Windows平台探测 -连接目标 $连接目标 -端口 $SSH端口 -发布通道 $本地信息.发布通道 -提交号 $本地信息.提交号
			if (-not $回退标记) { throw }
		}
	}
	if ($null -eq $环境) {
		$单会话上下文 = 初始化-竞速上下文-Windows单会话 -发布通道 $本地信息.发布通道 -提交号 $本地信息.提交号
		$远程安装脚本文本 = $script:远程脚本_通用.Replace('__提交号__', $本地信息.提交号).Replace('__发布通道__', $本地信息.发布通道).Replace('__暂存目录__', 'AUTO').Replace('__清理未认证连接__', $(if ($清理未认证连接) { '1' } else { '0' }))
		Write-Host ('远程连接目标: {0}' -f $连接目标)
		Write-Host '远程系统类型: Windows（单会话全流程，平台由远端引导回执自动判定）'
		Write-Host ('已启用竞速模式：本地子进程下载+上传 与 远程自下载并行，暂存目录 {0}（远端产物已就位时本轮零下载，自动跳过竞速）' -f $单会话上下文.暂存目录)
		if ((执行-Windows单会话安装 -连接目标 $连接目标 -端口 $SSH端口 -脚本文本 $远程安装脚本文本 -竞速上下文 $单会话上下文) -eq '完成') {
			清除-SSH密码复用
			return
		}
		throw '远程 PowerShell 为 2.0（Win7 适配），当前扩展不支持该版本，安装已中止。'
	}

	Write-Host ('本机自动检测到的 VS Code 命令: {0}' -f $本地信息.命令路径)
	Write-Host ('本机自动检测到的发布通道: {0}' -f $本地信息.发布通道)
	Write-Host ('本机自动检测到的提交号: {0}' -f $本地信息.提交号)
	Write-Host ('远程连接目标: {0}' -f $连接目标)
	Write-Host ('远程系统类型: {0}' -f $环境.系统类型)
	if ([string]::IsNullOrWhiteSpace($环境.登录目录)) {
		Write-Host '未能解析远程登录目录，上传目标将使用相对路径。'
	} else {
		Write-Host ('远程登录目录: {0}' -f $环境.登录目录)
	}

	# 服务保活入口：只部署或移除包装脚本，不安装 Server、不启用竞速下载
	if ($仅服务保活) {
		if ($环境.系统类型 -ne 'Linux') {
			清除-SSH密码复用
			throw '服务保活仅支持 Linux 远程主机（依赖 setsid 脱离会话与 POSIX sh）。'
		}
		if ([string]::IsNullOrWhiteSpace($环境.登录目录)) {
			清除-SSH密码复用
			throw '无法解析远程登录目录，服务保活需要绝对路径，请确认远程 shell 能输出 $HOME。'
		}

		$保活动作 = if ($移除服务保活) { '移除' } else { '部署' }
		Write-Host ('执行服务保活{0}...' -f $保活动作)
		try {
			执行-接管编排 -远程登录目录 $环境.登录目录 `
				-提交号 $本地信息.提交号 -发布通道 $本地信息.发布通道 `
				-安装脚本文本 $null -需要sysroot阶段 $false -需要保活阶段 $true -保活动作 $保活动作 -竞速上下文 $null -每行回调 $null -会话 $接管会话
		} finally {
			清除-SSH密码复用
		}
		return
	}

	if ($环境.系统类型 -eq 'Linux') {
		# 远端内存提交余量预警（只警告不干预后续流程）：严格提交模式（overcommit=2）下余量耗尽时一切新内存分配都会失败，实测表现为新开终端报 forkpty(3) failed、服务端与扩展主机 V8 报 Committing semi space failed 堆溢出；通常是集群上其他任务占满全机提交额度所致，待其释放后重连即恢复
		if ($环境.严格提交模式 -and $null -ne $环境.提交余量KB -and $环境.提交余量KB -lt 4194304) {
			Write-Host ('警告: 远端内存提交余量仅 {0:N1} GB（严格提交模式下全机额度接近上限），新开终端或扩展主机可能报 forkpty 失败/堆内存溢出；通常是集群上其他任务占满所致，与本工具无关，待其释放后重连即可。' -f ($环境.提交余量KB / 1MB))
		}
		# 旧 glibc 兼容（官方 sysroot 妥协方案）：VS Code 1.99+ 的 server 要求 glibc >= 2.28，老系统（如 CentOS 7 glibc 2.17）需在家目录部署 sysroot 并注入 VSCODE_SERVER_CUSTOM_GLIBC_* 环境变量
		$兼容性sysroot目录 = ''
		# glibc 必须来自同一次环境探测；缺失视为探测失败，不再另起逐项试探。
		$glibc版本 = $环境.Glibc版本
		if ($null -eq $glibc版本) { throw '环境探测未返回 glibc 版本，安装已中止。' }
		Write-Host ('远程 glibc 版本: {0}' -f $glibc版本)
		if (($null -ne $glibc版本) -and ($glibc版本 -lt [version]'2.28')) {
			if ([string]::IsNullOrWhiteSpace($环境.登录目录)) {
				Write-Host '警告: 远程 glibc 过旧且登录目录未知，无法自动部署 sysroot；Remote-SSH 连接将因先决条件失败。'
			} else {
				# sysroot 妥协方案的硬性前提：glibc 2.28 的 loader 要求内核 ≥ 3.2，旧内核（如 CentOS 6 的 2.6.32）上 loader 启动即报 FATAL: kernel too old 拒绝加载任何程序，补丁与安装均无意义。
				$内核版本 = $环境.内核版本
				if ($null -eq $内核版本) { throw '旧 glibc 主机需要内核版本判定兼容性，但环境探测未返回内核版本，安装已中止。' }
				Write-Host ('远程内核版本: {0}' -f $内核版本)
				if (($null -ne $内核版本) -and ($内核版本 -lt [version]'3.2')) {
					清除-SSH密码复用
					throw ('远程内核 {0} 过旧：glibc 2.28 运行时要求内核不低于 3.2，旧内核上 loader 启动即报 FATAL: kernel too old 拒绝运行，sysroot 妥协方案无解（实测 /bin/ls 都无法加载）。请升级主机内核/系统，或对该主机改用支持旧内核的旧版 VS Code。' -f $内核版本)
				}
				Write-Host ('远程 glibc {0} < 2.28，不满足 VS Code Server 先决条件，自动部署官方 sysroot 妥协方案...' -f $glibc版本)
				# 部署动作本身已并入接管编排的 sysroot 阶段；这里只定目录。旧 glibc 主机同时启用原生组件补丁阶段
				$兼容性sysroot目录 = ($环境.登录目录.TrimEnd('/', '\')) + '/vscode-sysroot'
			}
		}

		# Linux 远程主机走 sh 安装流程；能确定暂存目录与远程架构时启用竞速（本地子进程下载+上传 与 远程自下载 并行，先完成者胜）
		$竞速上下文 = 初始化-竞速上下文 -环境 $环境 -发布通道 $本地信息.发布通道 -提交号 $本地信息.提交号 -需要sysroot材料 (-not [string]::IsNullOrWhiteSpace($兼容性sysroot目录))
		$本地供给 = New-Object System.Collections.ArrayList
		$回调包 = $null
		$每行回调 = $null
		if ($null -ne $竞速上下文) {
			Write-Host ('已启用竞速模式：本地子进程下载+上传 与 远程自下载并行，暂存目录 {0}（远端产物已就位时本轮零下载，自动跳过竞速）' -f $竞速上下文.暂存目录)
			# sysroot 素材属于安装前的独立阶段；CLI 与服务端由预备标记一次性同时启动，进度快照汇入 preconnect 的单一共享汇报器。
			$素材上下文 = [pscustomobject]@{
				暂存目录 = $竞速上下文.暂存目录
				包扩展名 = $竞速上下文.包扩展名
				提交号 = $竞速上下文.提交号
				分隔符 = $竞速上下文.分隔符
				架构标识 = $竞速上下文.架构标识
				产物列表 = @($竞速上下文.产物列表 | Where-Object { $_.产物名 -notin @('CLI', '服务端') })
			}
			if ($素材上下文.产物列表.Count -gt 0) {
				foreach ($单个 in (启动-本地竞速供给 -竞速上下文 $素材上下文 -系统类型 $环境.系统类型)) {
					[void]$本地供给.Add($单个)
				}
			}
			$回调包 = 新建-供给回调 -竞速上下文 $竞速上下文 -系统类型 $环境.系统类型
			$调度回调 = $回调包.回调
			$停止供给动作 = ${function:停止-供给进程树}
			$停止产物动作 = ${function:停止-指定产物供给}
			$每行回调 = {
				param($行)
				& $调度回调 $行
				if ($行 -match '竞速获胜|本轮零下载') {
					& $停止供给动作 -供给 @($本地供给.ToArray())
				}
				if ($行 -match '竞速决出：(?<产物>[^\s]+?)\s*由远程自下载获胜') {
					& $停止产物动作 -供给 @($本地供给.ToArray()) -产物名 $Matches['产物']
				}
			}.GetNewClosure()
		} else {
			Write-Host '未启用竞速模式（登录目录或远程架构无法确定），由远程单独下载。'
		}

		$远程安装脚本 = $script:远程脚本_Linux
		$远程安装脚本 = $远程安装脚本.Replace('__提交号__', $本地信息.提交号)
		$远程安装脚本 = $远程安装脚本.Replace('__发布通道__', $本地信息.发布通道)
		$远程安装脚本 = $远程安装脚本.Replace('__暂存目录__', $(if ($null -ne $竞速上下文) { $竞速上下文.暂存目录 } else { '' }))
		$远程安装脚本 = $远程安装脚本.Replace('__兼容性目录__', $兼容性sysroot目录)

		# 全阶段合并执行：sysroot → 安装 → 原生补丁 →（可选）保活检修 → 清理 全部在单次上传后的单次远程会话里完成
		try {
			执行-接管编排 -远程登录目录 $环境.登录目录 `
				-提交号 $本地信息.提交号 -发布通道 $本地信息.发布通道 `
				-安装脚本文本 $远程安装脚本 -需要sysroot阶段 (-not [string]::IsNullOrWhiteSpace($兼容性sysroot目录)) `
				-需要保活阶段 $含服务保活 -保活动作 '部署' -竞速上下文 $竞速上下文 -每行回调 $每行回调 -会话 $接管会话
		} finally {
		# 收尾：击杀独立素材供给与回调启动的 CLI/服务端供给，并回收全部日志。
		$全部本地供给 = @($本地供给.ToArray())
		if ($null -ne $回调包) { $全部本地供给 += @($回调包.供给容器.ToArray()) }
		等待-供给进程并回收日志 -供给 $全部本地供给
	}
	清除-SSH密码复用
	return
}

}

执行-扩展安装 -远程主机 $远程主机 -本地版本 $本地版本 -仅服务保活:$仅服务保活 -移除服务保活:$移除服务保活 -含服务保活:$含服务保活
