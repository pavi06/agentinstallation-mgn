param (
    [switch]$test=$false,
    [switch]$installAgent=$false,
    [switch]$shutdown=$false,
    [switch]$ssmCheck=$false,
    [string]$file='servers.csv',
    [int]$maxConcurrentTasks=5
)

function Write-Table {
    param([PSCustomObject]$table)

    Clear-Host
    $table.Values | Select-Object -Property @{
        Name='ServerName'
        Expression = {
            "$([char]27)[0m$($_.ServerName)"
        }
    }, IP, Status, Result | Format-Table -AutoSize
}

function Invoke-ParallelTask {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true, Position=0)]
        [scriptblock]$ScriptBlock,

        [Parameter(Mandatory=$true, Position=1)]
        [object[]]$ArgumentLists,

        [Parameter(Mandatory=$true, Position=2)]
        [int]$MaxConcurrentTasks
    )

    if ($MaxConcurrentTasks -le 0) {
        Write-Error "MaxConcurrentTasks must be a positive integer."
        return
    }

    [System.Collections.ArrayList]$activeJobs = @()
    $allResults = @()
    $taskCounter = 0

    $table = [ordered]@{}
    foreach ($arguments in $ArgumentLists) {
        $table[$arguments.serverName] += [PSCustomObject]@{
            ServerName = $arguments.serverName
            IP = $arguments.ip
            Status = 'Not Started'
            Result = $null
        }
    }
    Write-Table -table $table

    foreach ($arguments in $ArgumentLists) {
        $taskCounter++
        while ($activeJobs.Count -ge $MaxConcurrentTasks) {
            $completedJob = Wait-Job -Job $activeJobs -Any -Timeout 1
            if ($completedJob) {
                $jobResults = Receive-Job -Job $completedJob -Keep
                $allResults += $jobResults
                $activeJobs.Remove($completedJob) | Out-Null
                Remove-Job -Job $completedJob -Force | Out-Null
                $state = $completedJob.State
                $table[$completedJob.Name].Status = $state
                if ($state -eq 'Failed') {
                    $table[$completedJob.Name].Result = "Error: $($completedJob.ChildJobs[0].JobStateInfo.Reason.Message)"
                } else {
                    $table[$completedJob.Name].Result = $jobResults | Select-Object -Last 1
                }
            } else {
                foreach ($job in $activeJobs) {
                    $table[$job.Name].Result = Receive-Job -Job $job -Keep | Select-Object -Last 1
                }
            }
            Write-Table -table $table
        }

        $sb = {
            $sb = [ScriptBlock]::Create($using:ScriptBlock)
            $tmp = $using:arguments
            $arguments = @{}
            $tmp.psobject.Properties | ForEach-Object { $arguments[$_.Name] = $_.Value }
            & $sb @arguments
        }
        $newJob = Start-Job -ScriptBlock $sb -Name $arguments.serverName -Init ([ScriptBlock]::Create("Set-Location '$pwd'"))
        $activeJobs.Add($newJob) | Out-Null
        $table[$newJob.Name].Status = 'Running'
        Write-Table -table $table
    }

    while ($activeJobs.Count -gt 0) {
        $completedJob = Wait-Job -Job $activeJobs -Any -Timeout 1
        if ($completedJob) {
            $jobResults = Receive-Job -Job $completedJob -Keep
            $allResults += $jobResults

            $activeJobs.Remove($completedJob) | Out-Null
            Remove-Job -Job $completedJob -Force | Out-Null
            $state = $completedJob.State
            $table[$completedJob.Name].Status = $state
            if ($state -eq 'Failed') {
                $table[$completedJob.Name].Result = "Error: $($completedJob.ChildJobs[0].JobStateInfo.Reason.Message)"
            } else {
                $table[$completedJob.Name].Result = $jobResults | Select-Object -Last 1
            }
        } else {
            foreach ($job in $activeJobs) {
                $table[$job.Name].Result = Receive-Job -Job $job -Keep | Select-Object -Last 1
            }
        }
        start-sleep -seconds 1
        Write-Table -table $table
    }
}

function Test-Windows {
    param (
        [string]$serverName,
        [string]$ip,
        [PSCredential]$creds
    )
    $constants = Import-PowerShellDataFile -Path ".\constants.psd1"
    try {
        Test-WsMan -ComputerName $ip -Port 5985 -ErrorAction Stop | out-null
        Get-WmiObject -Class Win32_OperatingSystem -ComputerName $ip -Credential $creds -ErrorAction Stop | out-null
        $hostname = Invoke-Command -ComputerName $ip -ScriptBlock {hostname} -Credential $creds
        if ($null -eq $hostname) {
            return "$($constants.COLOR_RED)Hostname could not be retrieved$($constants.COLOR_RESET)"
        }
        elseif ($hostname -ine $serverName) {
            return "$($constants.COLOR_YELLOW)Retrieved hostname($($hostname)) is different$($constants.COLOR_RESET)"
        }
        else {
            return "$($constants.COLOR_GREEN)Test Successful$($constants.COLOR_RESET)"
        }
    }
    catch {
        return "$($constants.COLOR_RED)$($_.Exception.Message)$($constants.COLOR_RESET)"
    }
}

function Install-WindowsAgent {
    param (
        [string]$serverName,
        [string]$ip,
        [PSCredential]$creds,
        [string]$region,
        [string]$awsAccessKeyId,
        [string]$awsSecretAccessKey,
        [Hashtable]$installedServers
    )
    $constants = Import-PowerShellDataFile -Path ".\constants.psd1"
    try {
        $count = @($installedServers[$region].items | Where-Object {$_.sourceProperties.identificationHints.hostname -ieq "$serverName" -or $_.sourceProperties.identificationHints.hostname -ieq "$serverName.q2dc.local"}).Count
        if ($count -eq 1) {
            Write-Output "$($constants.COLOR_GREEN)Agent Already Installed$($constants.COLOR_RESET)"
            return
        }
        elseif ($count -gt 1) {
            Write-Output "$($constants.COLOR_GREEN)More than one found in console$($constants.COLOR_RESET)"
            return
        }

        Invoke-Command -ComputerName $ip -Credential $creds -ScriptBlock {
            param($serverName, $region, $awsAccessKeyId, $awsSecretAccessKey, $ip)
            $directoryPath = "C:\temp"
            $sourceUrl = "https://aws-application-migration-service-$($region).s3.$($region).amazonaws.com/latest/windows/AwsReplicationWindowsInstaller.exe"
            if (-Not (Test-Path -Path $directoryPath)) {
                Write-Output "Creating c:\temp directory"
                New-Item -ItemType Directory -Path $directoryPath | Out-Null
            }
            $destinationPath = "C:\Temp\AwsReplicationWindowsInstaller.exe"
            Write-Output "Downloading MGN agent"
            Invoke-WebRequest -Uri $sourceUrl -OutFile $destinationPath
            Write-Output "Installation file downloaded at location $destinationPath"

            $installerPath = "C:\Temp\AwsReplicationWindowsInstaller.exe"
            $arguments = "--region $region --aws-access-key-id $awsAccessKeyId --aws-secret-access-key $awsSecretAccessKey --no-prompt"
            Write-Output "Deploying MGN agent"
            Start-Process -FilePath $installerPath -ArgumentList $arguments -Wait
            Write-Output "$($constants.COLOR_GREEN)Deployed$($constants.COLOR_RESET)"
        } -ArgumentList $serverName, $region, $awsAccessKeyId, $awsSecretAccessKey, $ip
    }
    catch {
        Write-Output "$($constants.COLOR_RED)$($_.Exception.Message)$($constants.COLOR_RESET)"
    }
}

function Stop-Windows {
    param (
        [string]$serverName,
        [string]$ip,
        [PSCredential]$creds
    )

    $constants = Import-PowerShellDataFile -Path ".\constants.psd1"
    try {
        Write-Output "Shutdown initiated"
        Stop-Computer -ComputerName $ip -Credential $creds -Force

        $attempts = 0
        $maxAttempts = 60
        $pingInterval = 5 # seconds
        while  ($attempts -lt $maxAttempts) {
            $attempts++
            $pingResult = Test-Connection -ComputerName $ip -Count 1 -ErrorAction SilentlyContinue
            if ($null -eq $pingResult) {
                Write-Output "$($constants.COLOR_GREEN)Shutdown successful$($constants.COLOR_RESET)"
                break
            }
            Start-Sleep -Seconds $pingInterval
        }

        if ($attempts -ge $maxAttempts) {
            Write-Output "$($constants.COLOR_YELLOW)Shutdown initiated but did not go offline$($constants.COLOR_RESET)"
        }
    }

    catch {
        Write-Output "$($constants.COLOR_RED)$($_.Exception.Message)$($constants.COLOR_RESET)"
    }
}

function Test-SSMWindows {
    param (
        [string]$serverName,
        [string]$ip,
        [PSCredential]$creds
    )
    $constants = Import-PowerShellDataFile -Path ".\constants.psd1"
    try {
        $attempts = 0
        $maxAttempts = 120
        $pingInterval = 5 # seconds
        while  ($attempts -lt $maxAttempts) {
            $attempts++
            $pingResult = Test-Connection -ComputerName $ip -Count 1 -ErrorAction SilentlyContinue
            if ($null -ne $pingResult) {
                Write-Output "$($constants.COLOR_YELLOW)Server Offline$($constants.COLOR_RESET)"
            } else {
                $sb = {
                    Get-Service AmazonSSMAgent
                }
                $result = Invoke-Command -ComputerName $ip -Credential $creds -ScriptBlock $sb -ErrorAction SilentlyContinue
                if($null -eq $result) {
                    Write-Output "$($constants.COLOR_YELLOW)SSMAgent Not Installed$($constants.COLOR_RESET)"
                } elseif($result.Status -eq "Running") {
                    Write-Output "$($constants.COLOR_GREEN)SSMAgent Running$($constants.COLOR_RESET)"
                    break
                } else {
                    Write-Output "$($constants.COLOR_YELLOW)SSMAgent Status: $($result.Status)$($constants.COLOR_RESET)"
                }
            }
            Start-Sleep -Seconds $pingInterval
        }

        if ($attempts -ge $maxAttempts) {
            Write-Output "$($constants.COLOR_RED)SSMAgent Not Installed or Started within the specified time$($constants.COLOR_RESET)"
        }
    }

    catch {
        Write-Output $($_.Exception.Message)
    }
}

function Test-Linux {
    param (
        [string]$serverName,
        [string]$ip,
        [pscredential]$creds
    )

    $constants = Import-PowerShellDataFile -Path ".\constants.psd1"
    $session = $null

    try {
        $session = New-SSHSession -ComputerName $ip -Credential $creds -Force -ErrorAction Stop
        $result = Invoke-SSHCommand -SSHSession $session -Command "hostname"
        $hostname = $result.Output

        if ($null -eq $hostname) {
            return "$($constants.COLOR_RED)Hostname could not be retrieved.$($constants.COLOR_RESET)"
        }

        elseif ($hostname -ine $serverName -and $hostname -ine "$($serverName).q2dc.local") {
            return "$($constants.COLOR_YELLOW)Retrieved hostname($($hostname)) is different$($constants.COLOR_RESET)"
        }

        else {
            return "$($constants.COLOR_GREEN)Test Successful$($constants.COLOR_RESET)"
        }
    }

    catch {
        return "$($constants.COLOR_RED)$($_.Exception.Message)$($constants.COLOR_RESET)"
    }

    finally {
        if ($null -ne $session -and $session.IsConnected) {
            Remove-SSHSession -SSHSession $session -ErrorAction SilentlyContinue
        }
    }
}


function Install-LinuxAgent {
    param (
        [string]$serverName,
        [string]$ip,
        [PSCredential]$creds,
        [string]$region,
        [string]$awsAccessKeyId,
        [string]$awsSecretAccessKey,
        [Hashtable]$installedServers
    )
    $session = $null
    $constants = Import-PowerShellDataFile -Path ".\constants.psd1"
    try {
        $count = @($installedServers[$region].items | Where-Object {$_.sourceProperties.identificationHints.hostname -ieq "$serverName" -or $_.sourceProperties.identificationHints.hostname -ieq "$serverName.q2dc.local"}).Count
        if ($count -eq 1) {
            Write-Output "$($constants.COLOR_GREEN)Agent Already Installed$($constants.COLOR_RESET)"
            return
        }
        elseif ($count -gt 1) {
            Write-Output "$($constants.COLOR_GREEN)More than one found in console$($constants.COLOR_RESET)"
            return
        }
        $session = New-SSHSession -ComputerName $ip -Credential $creds -Force -ErrorAction Stop
        $linuxUsername = $creds.UserName
        $linuxPassword = $creds.Password
        $stream = New-SSHShellStream -Session $session
        Write-Output "Downloading MGN agent"
        Invoke-SSHCommand -SSHSession $session -Command "curl https://aws-application-migration-service-$($region).s3.$($region).amazonaws.com/latest/linux/aws-replication-installer-init -o ./aws-replication-installer-init"
        Write-Output "Marking agent as executable"
        Invoke-SSHStreamExpectSecureAction -ShellStream $stream -Command "sudo chmod +x aws-replication-installer-init" -ExpectString "[sudo] password for $($linuxUsername):" -SecureAction $linuxPassword
        Write-Output "Installing Agent"
        Invoke-SSHStreamShellCommand -ShellStream $stream -Command "sudo ./aws-replication-installer-init --region $region --aws-access-key-id $awsAccessKeyId --aws-secret-access-key $awsSecretAccessKey --no-prompt"
        $servers = aws mgn describe-source-servers --output json --region $region
        $servers = $servers | ConvertFrom-Json
        $count = @($servers.items | Where-Object {$_.sourceProperties.identificationHints.hostname -ieq "$serverName" -or $_.sourceProperties.identificationHints.hostname -ieq "$serverName.q2dc.local"}).Count
        if ($count -eq 1) {
            Write-Output "$($constants.COLOR_GREEN)Agent Installed$($constants.COLOR_RESET)"
        } else {
            Write-Output "$($constants.COLOR_YELLOW)Unable to locate in AWS. Verify.$($constants.COLOR_RESET)"
        }
    }
    catch {
        return "$($constants.COLOR_RED)$($_.Exception.Message)$($constants.COLOR_RESET)"
    }
    finally {
        if ($null -ne $session -and $session.IsConnected) {
            Remove-SSHSession -SSHSession $session -ErrorAction SilentlyContinue
        }
    }
}

function Stop-Linux {
    param (
        [string]$serverName,
        [string]$ip,
        [PSCredential]$creds
    )

    $constants = Import-PowerShellDataFile -Path ".\constants.psd1"
    $session = $null

    try {
        $session = New-SSHSession -ComputerName $ip -Credential $creds -Force -ErrorAction Stop
        $linuxUsername = $creds.UserName
        $linuxPassword = $creds.Password
        $stream = New-SSHShellStream -Session $session
        Invoke-SSHStreamExpectSecureAction -ShellStream $stream -Command "sudo shutdown -h now" -ExpectString "[sudo] password for $($linuxUsername):" -SecureAction $linuxPassword
    }

    catch {
        return "$($constants.COLOR_RED)$($_.Exception.Message)$($constants.COLOR_RESET)"
    }

    finally {
        if ($null -ne $session -and $session.IsConnected) {
            Remove-SSHSession -SSHSession $session -ErrorAction SilentlyContinue
        }
    }
}


function Main {
    $providedParams = @($test, $installAgent, $shutdown, $ssmCheck | Where-Object { $_.IsPresent })
    if ($providedParams.Count -gt 1) {
        Write-Host "More than one option specified" -ForegroundColor Red
        exit 1
    }
    if ($providedParams.Count -eq 0) {
        $validInput = $false
        do {
            $validInput = $true
            Write-Host "No parameters provided. Please choose one:"
            Write-Host "1. Test Instances"
            Write-Host "2. Install Agents"
            Write-Host "3. Shutdown Instances"
            Write-Host "4. Check SSM"
            $choice = Read-Host "Enter your choice"
            switch ($choice) {
                "1" { $test = $true }
                "2" { $installAgent = $true }
                "3" { $shutdown = $true }
                "4" { $ssmCheck = $true }
                default { 
                    Write-Host "Invalid Choice" -ForegroundColor Red
                    $validInput = $false
                }
            }
        } while (-not $validInput)
    }
    if ($shutdown) {
        $confirmation = Read-Host "Are you sure you want to shutdown the instances? (yes/no)"
        if ($confirmation -ne "yes") { 
            Write-Host "Shutdown cancelled." -ForegroundColor Yellow
            return
        }
    }

    $csvRows = Import-Csv -Path $file
    if ($csvRows.Count -eq 0) {
        Write-Host "Empty CSV File" -ForegroundColor Red 
        return 
    }

    $requiredCols = @("serverName", "oldIP", "newIP", "os")

    if ($installAgent) { 
        $requiredCols += "region" 
    }

    $missingCols = $requiredCols | Where-Object { $_ -notin $csvRows[0].PSObject.Properties.Name }
    if ($missingCols.Count -gt 0) { 
        Write-Host "Missing columns: $missingCols" -ForegroundColor Red
        return
    }

    $awsAccessKeyId = $null
    $awsSecretAccessKey = $null
    if ($installAgent) {
        $awsAccessKeyId = Read-Host -Prompt "Enter AWS Access Key ID"
        $awsSecretAccessKey = Read-Host -Prompt "Enter AWS Secret Access Key"
    }
    if ($test) {
        $ipChoice = $null
        $validInput = $false
        do {
            Write-Host "What IPs do you want to test?"
            Write-Host "1. Old IP"
            Write-Host "2. New IP"
            $ipChoice = Read-Host "Enter your choice"
            $validInput = $true
            switch ($ipChoice) {
                "1" {
                    $csvRows = $csvRows | ForEach-Object {
                        $_ | Add-Member -Name 'ip' -Value $_.oldIP -Type NoteProperty
                        $_
                    }
                }
                "2" {
                    $csvRows = $csvRows | ForEach-Object {
                        $_ | Add-Member -Name 'ip' -Value $_.newIP -Type NoteProperty
                        $_
                    }
                }
                default {
                    Write-Host "Invalid Choice" -ForegroundColor Red
                    $validInput = $false
                }
            }
        } while (-not $validInput)
    }
    elseif ($shutdown -or $installAgent) {
       $csvRows = $csvRows | ForEach-Object {
            $_ | Add-Member -Name 'ip' -Value $_.oldIP -Type NoteProperty
            $_
        }
    } else {
        $csvRows = $csvRows | ForEach-Object {
            $_ | Add-Member -Name 'ip' -Value $_.newIP -Type NoteProperty
            $_
        }
    }

    $installedServers = @{}
    if ($installAgent) {
        $Env:AWS_ACCESS_KEY_ID = $awsAccessKeyId
        $Env:AWS_SECRET_ACCESS_KEY = $awsSecretAccessKey
        $regions = @("ap-southeast-1")
        foreach ($region in $regions) {
            $installedServers[$region] = aws mgn describe-source-servers --output json --region $region | ConvertFrom-Json
        }
    }
    $csvRows = $csvRows | ForEach-Object {
        $_ | Add-Member -Name 'awsAccessKeyId' -Value $awsAccessKeyId -Type NoteProperty
        $_ | Add-Member -Name 'awsSecretAccessKey' -Value $awsSecretAccessKey -Type NoteProperty
        $_ | Add-Member -Name 'installedServers' -Value $installedServers -Type NoteProperty
        $_
    }
    $windowsServers = @($csvRows | Where-Object { $_.os -ieq "windows" })
    $linuxServers = @($csvRows | Where-Object { $_.os -ieq "linux" })
    $otherServers = @($csvRows | Where-Object { $_.os -ine "windows" -and $_.os -ine "linux" })

    if ($otherServers.Count -gt 0) {
        Write-Host "Unsupported operating system: $($otherServers.os)." -ForegroundColor Red
        return
    }
    
    $windowsCreds = $null
    $linuxCreds = $null
    
    if ($windowsServers.Count -gt 0) {
        $windowsUsername = Read-Host -Prompt "Enter Windows Username"
        $windowsPassword = Read-Host -Prompt "Enter Windows Password" -AsSecureString
        $windowsCreds = New-Object System.Management.Automation.PSCredential($windowsUsername, $windowsPassword)
    }
    if ($linuxServers.Count -gt 0) {
        $linuxCreds = Get-Credential -Message "Enter Linux Credentials"
    }
    if ($windowsServers.Count -gt 0) {
        $windowsServers = $windowsServers | ForEach-Object {
            $_ | Add-Member -Name 'creds' -Value $windowsCreds -Type NoteProperty
            $_
        }

        if ($test) {
            Invoke-ParallelTask -ScriptBlock ${Function:Test-Windows} -ArgumentLists $windowsServers -MaxConcurrentTasks $maxConcurrentTasks
        } elseif ($installAgent) {
            Invoke-ParallelTask -ScriptBlock ${Function:Install-WindowsAgent} -ArgumentLists $windowsServers -MaxConcurrentTasks $maxConcurrentTasks
        } elseif ($shutdown) {
            Invoke-ParallelTask -ScriptBlock ${Function:Stop-Windows} -ArgumentLists $windowsServers -MaxConcurrentTasks $maxConcurrentTasks
        } elseif ($ssmCheck) {
            Invoke-ParallelTask -ScriptBlock ${Function:Test-SSMWindows} -ArgumentLists $windowsServers -MaxConcurrentTasks $maxConcurrentTasks
        }
    }

    if ($linuxServers.Count -gt 0) {
        if ($windowsServers.Count -gt 0) {
            Write-Host "Press any key to continue..."
            [void][System.Console]::ReadKey($true)
        }

        $linuxServers = $linuxServers | ForEach-Object {
            $_ | Add-Member -Name 'creds' -Value $linuxCreds -Type NoteProperty
            $_
        }

        if ($test) {
            Invoke-ParallelTask -ScriptBlock ${Function:Test-Linux} -ArgumentLists $linuxServers -MaxConcurrentTasks $maxConcurrentTasks
        } elseif ($installAgent) {
            Invoke-ParallelTask -ScriptBlock ${Function:Install-LinuxAgent} -ArgumentLists $linuxServers -MaxConcurrentTasks $maxConcurrentTasks
        } elseif ($shutdown) {
            Invoke-ParallelTask -ScriptBlock ${Function:Stop-Linux} -ArgumentLists $linuxServers -MaxConcurrentTasks $maxConcurrentTasks
        }
    }
}
Main

