#define AppName       "Osmium"
#define AppVersion    "next-2.16"
#define AppVersionNum "1.3.0.45"
#define AppPublisher  "Osmium"
#define AppExe        "Osmium.exe"
#define AppId         "{{D84B93F2-6C1E-4A95-8B27-5E3C1094F6A2}"
#define SrcDir        "..\src\Osmium.App\bin\x64\Release\net8.0-windows10.0.26100.0\win-x64"
#define IconFile      "..\assets\osmium.ico"
#define FontName      "Microsoft YaHei UI"
#define OutDir        "installer"

[Setup]
AppId={#AppId}
AppName={#AppName}
AppVersion={#AppVersion}
AppVerName={#AppName} {#AppVersion}
AppPublisher={#AppPublisher}
AppCopyright=Copyright (C) 2026 {#AppPublisher}
VersionInfoVersion={#AppVersionNum}
VersionInfoProductVersion={#AppVersionNum}
VersionInfoDescription={#AppName} {#AppVersion} Installer

DefaultDirName={localappdata}\Programs\{#AppName}
DefaultGroupName={#AppName}
DisableWelcomePage=yes
DisableProgramGroupPage=yes
DisableDirPage=auto
DisableReadyPage=no
DisableFinishedPage=yes
ShowLanguageDialog=no

ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
PrivilegesRequired=admin
MinVersion=10.0.19041

OutputDir={#OutDir}
OutputBaseFilename={#AppName}_Setup_{#AppVersion}
Compression=lzma2/ultra64
SolidCompression=yes
LZMAUseSeparateProcess=yes

WizardStyle=modern dynamic includetitlebar
WizardSizePercent=110
SetupIconFile={#IconFile}
UninstallDisplayIcon={app}\{#AppExe}
UninstallDisplayName={#AppName}

CloseApplications=force
CloseApplicationsFilter=*.exe,*.dll
RestartApplications=no
AllowNoIcons=yes

[Languages]
Name: "chs"; MessagesFile: "ChineseSimplified.isl"
Name: "en"; MessagesFile: "compiler:Default.isl"

[CustomMessages]
chs.DownloadingWebView2=正在获取必要组件(Microsoft Edge WebView2运行时)...
chs.InstallingWebView2=正在部署必要组件(Microsoft Edge WebView2运行时)，请稍候...
chs.InstallFailedWebView2=必要组件(Microsoft Edge WebView2运行时)部署未成功。请稍后手动安装环境，主程序将继续安装。
chs.DownloadFailedWebView2=无法获取必要组件(Microsoft Edge WebView2运行时)。请检查网络连接状态，或稍后手动完成安装。主程序将继续安装。

chs.RuntimeExecFailed=必要组件安装程序无法执行。请稍后手动安装环境，主程序将继续安装。
chs.InstallingDrivers=正在部署超级虚拟屏、虚拟声卡与虚拟外设驱动，请稍候...
chs.InstallingService=正在注册系统辅助服务，请稍候...

en.DownloadingWebView2=Retrieving prerequisite (Microsoft Edge WebView2 Runtime)...
en.InstallingWebView2=Deploying prerequisite (Microsoft Edge WebView2 Runtime), please wait...
en.InstallFailedWebView2=The deployment of the prerequisite (Microsoft Edge WebView2 Runtime) was unsuccessful. Please install it manually later. The main installation will now continue.
en.DownloadFailedWebView2=Unable to retrieve the prerequisite (Microsoft Edge WebView2 Runtime). Please verify your network connection or install it manually later. The main installation will now continue.

en.RuntimeExecFailed=The prerequisite installer failed to execute. Please install it manually later. The main installation will now continue.
en.InstallingDrivers=Deploying Super Virtual Display, Virtual Audio, and USB drivers, please wait...
en.InstallingService=Registering Osmium system service, please wait...

[Tasks]
Name: "desktopicon";    Description: "创建桌面快捷方式";       GroupDescription: "附加快捷方式:"
Name: "startmenu";      Description: "创建开始菜单快捷方式";   GroupDescription: "附加快捷方式:"
Name: "contextmenu";    Description: "添加右键菜单（通过 Osmium 发送文件）"; GroupDescription: "附加快捷方式:"
Name: "installdrivers"; Description: "安装超级虚拟屏、虚拟声卡与外设驱动"; GroupDescription: "驱动与组件:"
Name: "autostart";      Description: "开机自启动";             GroupDescription: "其他:"; Flags: unchecked

[Files]
Source: "{#SrcDir}\{#AppExe}";  DestDir: "{app}";         Flags: ignoreversion
Source: "{#SrcDir}\drivers\*";  DestDir: "{app}\drivers"; Flags: ignoreversion recursesubdirs createallsubdirs; Excludes: "*.pdb,*.lib,*.exp"
Source: "{#SrcDir}\*";          DestDir: "{app}";         Flags: ignoreversion recursesubdirs createallsubdirs; Excludes: "*.pdb,*.lib,*.exp,*.xml,BuildHost-*,obj\*,drivers\*"

[Icons]
Name: "{group}\{#AppName}";          Filename: "{app}\{#AppExe}"; IconFilename: "{app}\{#AppExe}"; WorkingDir: "{app}"; Tasks: startmenu
Name: "{group}\卸载{#AppName}";     Filename: "{uninstallexe}"; Tasks: startmenu
Name: "{autodesktop}\{#AppName}";    Filename: "{app}\{#AppExe}"; IconFilename: "{app}\{#AppExe}"; WorkingDir: "{app}"; Tasks: desktopicon

[Registry]
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; \
    ValueType: string; ValueName: "{#AppName}"; ValueData: """{app}\{#AppExe}"" --startup"; \
    Flags: uninsdeletevalue; Tasks: autostart
Root: HKCU; Subkey: "Software\Classes\*\shell\OsmiumSend"; \
    ValueType: string; ValueName: ""; ValueData: "通过 Osmium 发送到设备"; \
    Flags: uninsdeletekey; Tasks: contextmenu
Root: HKCU; Subkey: "Software\Classes\*\shell\OsmiumSend"; \
    ValueType: string; ValueName: "Icon"; ValueData: """{app}\{#AppExe}"",0"; \
    Tasks: contextmenu
Root: HKCU; Subkey: "Software\Classes\*\shell\OsmiumSend"; \
    ValueType: string; ValueName: "MultiSelectModel"; ValueData: "Player"; \
    Tasks: contextmenu
Root: HKCU; Subkey: "Software\Classes\*\shell\OsmiumSend\command"; \
    ValueType: string; ValueName: ""; ValueData: """{app}\{#AppExe}"" --send-file ""%1"""; \
    Tasks: contextmenu
Root: HKCU; Subkey: "Software\Classes\Directory\shell\OsmiumSend"; \
    ValueType: string; ValueName: ""; ValueData: "通过 Osmium 发送到设备"; \
    Flags: uninsdeletekey; Tasks: contextmenu
Root: HKCU; Subkey: "Software\Classes\Directory\shell\OsmiumSend"; \
    ValueType: string; ValueName: "Icon"; ValueData: """{app}\{#AppExe}"",0"; \
    Tasks: contextmenu
Root: HKCU; Subkey: "Software\Classes\Directory\shell\OsmiumSend"; \
    ValueType: string; ValueName: "MultiSelectModel"; ValueData: "Player"; \
    Tasks: contextmenu
Root: HKCU; Subkey: "Software\Classes\Directory\shell\OsmiumSend\command"; \
    ValueType: string; ValueName: ""; ValueData: """{app}\{#AppExe}"" --send-file ""%1"""; \
    Tasks: contextmenu

[Run]
Filename: "netsh"; Parameters: "advfirewall firewall delete rule name=""Osmium Remote Desktop"""; Flags: runhidden waituntilterminated
Filename: "netsh"; Parameters: "advfirewall firewall add rule name=""Osmium Remote Desktop"" dir=in action=allow program=""{app}\{#AppExe}"" enable=yes profile=any"; Flags: runhidden waituntilterminated
Filename: "netsh"; Parameters: "advfirewall firewall delete rule name=""Osmium Direct P2P (UDP)"""; Flags: runhidden waituntilterminated
Filename: "netsh"; Parameters: "advfirewall firewall add rule name=""Osmium Direct P2P (UDP)"" dir=in action=allow program=""{app}\{#AppExe}"" protocol=UDP enable=yes profile=any"; Flags: runhidden waituntilterminated
Filename: "netsh"; Parameters: "advfirewall firewall delete rule name=""Osmium Direct P2P (TCP)"""; Flags: runhidden waituntilterminated
Filename: "netsh"; Parameters: "advfirewall firewall add rule name=""Osmium Direct P2P (TCP)"" dir=in action=allow program=""{app}\{#AppExe}"" protocol=TCP enable=yes profile=any"; Flags: runhidden waituntilterminated
Filename: "netsh"; Parameters: "advfirewall firewall delete rule name=""Osmium Direct Signaling (TCP 47991)"""; Flags: runhidden waituntilterminated
Filename: "netsh"; Parameters: "advfirewall firewall add rule name=""Osmium Direct Signaling (TCP 47991)"" dir=in action=allow program=""{app}\{#AppExe}"" protocol=TCP localport=47991 enable=yes profile=any"; Flags: runhidden waituntilterminated
Filename: "netsh"; Parameters: "advfirewall firewall delete rule name=""Osmium Direct Discovery (UDP 47991)"""; Flags: runhidden waituntilterminated
Filename: "netsh"; Parameters: "advfirewall firewall add rule name=""Osmium Direct Discovery (UDP 47991)"" dir=in action=allow program=""{app}\{#AppExe}"" protocol=UDP localport=47991 enable=yes profile=any"; Flags: runhidden waituntilterminated
Filename: "{app}\{#AppExe}"; Parameters: "--install-service"; StatusMsg: "{cm:InstallingService}"; Flags: runhidden waituntilterminated
Filename: "{app}\{#AppExe}"; Parameters: "--install-drivers"; StatusMsg: "{cm:InstallingDrivers}"; Flags: runhidden waituntilterminated; Tasks: installdrivers
Filename: "{app}\{#AppExe}"; Parameters: "--post-update"; Description: "立即启动{#AppName}"; Flags: nowait runasoriginaluser skipifdoesntexist

[UninstallRun]
Filename: "netsh"; Parameters: "advfirewall firewall delete rule name=""Osmium Remote Desktop"""; Flags: runhidden waituntilterminated; RunOnceId: "RemoveOsmiumFirewallRule"
Filename: "netsh"; Parameters: "advfirewall firewall delete rule name=""Osmium Direct P2P (UDP)"""; Flags: runhidden waituntilterminated; RunOnceId: "RemoveOsmiumFirewallUdp"
Filename: "netsh"; Parameters: "advfirewall firewall delete rule name=""Osmium Direct P2P (TCP)"""; Flags: runhidden waituntilterminated; RunOnceId: "RemoveOsmiumFirewallTcp"
Filename: "netsh"; Parameters: "advfirewall firewall delete rule name=""Osmium Direct Signaling (TCP 47991)"""; Flags: runhidden waituntilterminated; RunOnceId: "RemoveOsmiumFirewallDirectTcp"
Filename: "netsh"; Parameters: "advfirewall firewall delete rule name=""Osmium Direct Discovery (UDP 47991)"""; Flags: runhidden waituntilterminated; RunOnceId: "RemoveOsmiumFirewallDirectUdp"
Filename: "{app}\{#AppExe}"; Parameters: "--restore-wol"; Flags: runhidden waituntilterminated skipifdoesntexist; RunOnceId: "RestoreOsmiumWol"
Filename: "{app}\{#AppExe}"; Parameters: "--disable-boot-service"; Flags: runhidden waituntilterminated skipifdoesntexist; RunOnceId: "DisableOsmiumBootService"
Filename: "{app}\{#AppExe}"; Parameters: "--uninstall-service"; Flags: runhidden waituntilterminated skipifdoesntexist; RunOnceId: "UninstallOsmiumService"
Filename: "{app}\{#AppExe}"; Parameters: "--uninstall-drivers"; Flags: runhidden waituntilterminated skipifdoesntexist; RunOnceId: "UninstallOsmiumDrivers"

[InstallDelete]
Type: filesandordirs; Name: "{app}\Cache"
Type: files; Name: "{app}\resources.pri"
Type: files; Name: "{app}\avcodec-63.dll"
Type: files; Name: "{app}\avutil-61.dll"
Type: files; Name: "{app}\swscale-10.dll"
Type: files; Name: "{app}\swresample-7.dll"

[UninstallDelete]
Type: filesandordirs; Name: "{app}\Cache"
Type: filesandordirs; Name: "{app}\Logs"
Type: dirifempty;     Name: "{app}"

[Code]

var
  GDesktopIconExists: Boolean;
  GIsUpgrade: Boolean;
  GChooseDirRequested: Boolean;
  GProcessesStopped: Boolean;
  DownloadPage: TDownloadWizardPage;

function DetectExistingInstall: Boolean;
var
  UninstKey: string;
begin
  UninstKey := 'Software\Microsoft\Windows\CurrentVersion\Uninstall\{D84B93F2-6C1E-4A95-8B27-5E3C1094F6A2}_is1';
  Result :=
    RegKeyExists(HKLM, UninstKey) or
    RegKeyExists(HKCU, UninstKey) or
    FileExists(ExpandConstant('{localappdata}\Programs\{#AppName}\{#AppExe}'));
end;

procedure ForceStopRunningOsmium;
var
  ResultCode: Integer;
  StoppedAny: Boolean;
  Attempt: Integer;
begin
  if GProcessesStopped then
    Exit;
  GProcessesStopped := True;
  StoppedAny := False;

  // Preserve user settings, autostart, WOL, boot service, and drivers during in-place upgrades:
  // stop OsmiumSvc and close running Osmium.exe silently without prompting the user, so remote
  // desktop updates never hang on a "Close Applications?" dialog or strand the remote host.
  //
  // CRITICAL: NEVER pass /T (kill process tree) to taskkill for Osmium.exe! When auto-updating
  // from inside Osmium.exe, this installer process IS a child of Osmium.exe, so /T would kill
  // the running installer itself mid-InitializeSetup and leave Osmium closed with no update.
  if Exec(ExpandConstant('{sys}\sc.exe'), 'stop OsmiumSvc', '', SW_HIDE, ewWaitUntilTerminated, ResultCode) then
  begin
    if ResultCode = 0 then
      StoppedAny := True;
  end;

  // Give Osmium.exe a brief moment to complete graceful self-exit when launched by the in-app updater.
  Sleep(450);

  // Terminate any remaining Osmium.exe processes (without /T) and wait until all file handles close.
  for Attempt := 1 to 8 do
  begin
    if Exec(ExpandConstant('{sys}\taskkill.exe'), '/F /IM {#AppExe}', '', SW_HIDE, ewWaitUntilTerminated, ResultCode) then
    begin
      if ResultCode = 128 then
        Break; // 128 = process not found; all Osmium.exe instances are gone
      if ResultCode = 0 then
        StoppedAny := True;
    end
    else
      Break;
    Sleep(400);
  end;

  if Exec(ExpandConstant('{sys}\taskkill.exe'), '/F /IM OsmiumSvc.exe', '', SW_HIDE, ewWaitUntilTerminated, ResultCode) then
  begin
    if ResultCode = 0 then
      StoppedAny := True;
  end;

  if StoppedAny then
    Sleep(500);
end;

function InitializeSetup: Boolean;
begin
  Result := True;
  GIsUpgrade := DetectExistingInstall();
  GChooseDirRequested := ExpandConstant('{param:CHOOSEDIR|0}') = '1';
  GProcessesStopped := False;
  // IMPORTANT: Do NOT kill Osmium.exe / OsmiumSvc here in InitializeSetup!
  // If a user launches Osmium_Setup_*.exe interactively over a remote session, killing
  // Osmium before wizard pages complete immediately severs remote control so the user
  // cannot click Next/Install. ForceStopRunningOsmium() runs in PrepareToInstall()
  // AFTER all wizard interaction is finished and BEFORE Restart Manager checks files.
end;

function ShouldSkipPage(PageID: Integer): Boolean;
begin
  Result := False;
  if GIsUpgrade and (not GChooseDirRequested) then
  begin
    if (PageID = wpWelcome) or (PageID = wpSelectDir) or (PageID = wpSelectTasks) or (PageID = wpReady) then
      Result := True;
  end;
end;

function GetWebView2Version(var Version: string): Boolean;
var
  RegKey: string;
begin
  RegKey := 'SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}';
  Result := RegQueryStringValue(HKLM, RegKey, 'pv', Version);
  if not Result then
    Result := RegQueryStringValue(HKCU, RegKey, 'pv', Version);

  if not Result then
  begin
    RegKey := 'SOFTWARE\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}';
    Result := RegQueryStringValue(HKLM, RegKey, 'pv', Version);
    if not Result then
      Result := RegQueryStringValue(HKCU, RegKey, 'pv', Version);
  end;
end;

function LeadingDigits(S: string): string;
var
  I: Integer;
begin
  Result := '';
  for I := 1 to Length(S) do
  begin
    if (S[I] >= '0') and (S[I] <= '9') then
      Result := Result + S[I]
    else
      Break;
  end;
end;

function CompareVersionStr(V1, V2: string): Integer;
var
  P1, P2: Integer;
  Num1, Num2: Integer;
begin
  Result := 0;
  while (V1 <> '') or (V2 <> '') do
  begin
    P1 := Pos('.', V1);
    if P1 = 0 then P1 := Length(V1) + 1;
    P2 := Pos('.', V2);
    if P2 = 0 then P2 := Length(V2) + 1;

    if P1 > 1 then Num1 := StrToIntDef(LeadingDigits(Copy(V1, 1, P1 - 1)), 0) else Num1 := 0;
    if P2 > 1 then Num2 := StrToIntDef(LeadingDigits(Copy(V2, 1, P2 - 1)), 0) else Num2 := 0;

    if Num1 < Num2 then
    begin
      Result := -1;
      Exit;
    end
    else if Num1 > Num2 then
    begin
      Result := 1;
      Exit;
    end;

    if P1 <= Length(V1) then V1 := Copy(V1, P1 + 1, Length(V1)) else V1 := '';
    if P2 <= Length(V2) then V2 := Copy(V2, P2 + 1, Length(V2)) else V2 := '';
  end;
end;

function NeedWebView2Update: Boolean;
var
  Version: string;
begin
  if GetWebView2Version(Version) then
  begin
    if CompareVersionStr(Version, '100.0.1185.39') <= 0 then
      Result := True
    else
      Result := False;
  end
  else
    Result := True;
end;

procedure EnsureWebView2Installed(SuppressPopups: Boolean);
var
  ResultCode: Integer;
begin
  if not NeedWebView2Update() then
    Exit;

  if SuppressPopups then
  begin
    try
      DownloadTemporaryFile('https://go.microsoft.com/fwlink/?linkid=2124701', 'WebView2Setup.exe', '', nil);
      Exec(ExpandConstant('{tmp}\WebView2Setup.exe'), '/silent /install', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
    except
      // Never block unattended/remote updates if WebView2 download fails offline
    end;
    Exit;
  end;

  DownloadPage.Show;
  try
    DownloadPage.Clear;
    DownloadPage.Add('https://go.microsoft.com/fwlink/?linkid=2124701', 'WebView2Setup.exe', '');
    try
      DownloadPage.SetText(ExpandConstant('{cm:DownloadingWebView2}'), '');
      DownloadPage.Download;
      DownloadPage.SetText(ExpandConstant('{cm:InstallingWebView2}'), '');

      if Exec(ExpandConstant('{tmp}\WebView2Setup.exe'), '/silent /install', '', SW_SHOW, ewWaitUntilTerminated, ResultCode) then
      begin
        if (ResultCode <> 0) and (ResultCode <> 1641) and (ResultCode <> 3010) then
        begin
           MsgBox(ExpandConstant('{cm:InstallFailedWebView2}'), mbError, MB_OK);
        end;
      end
      else
      begin
        MsgBox(ExpandConstant('{cm:RuntimeExecFailed}'), mbError, MB_OK);
      end;
    except
      if not DownloadPage.AbortedByUser then
        MsgBox(ExpandConstant('{cm:DownloadFailedWebView2}'), mbError, MB_OK);
    end;
  finally
    DownloadPage.Hide;
  end;
end;

function NextButtonClick(CurPageID: Integer): Boolean;
begin
  Result := True;

  if CurPageID = wpReady then
  begin
    // Check WebView2 BEFORE stopping running Osmium so any download/status UI stays visible
    // over a live remote session; ForceStopRunningOsmium() runs right after in PrepareToInstall().
    EnsureWebView2Installed(GIsUpgrade or WizardSilent);
  end;
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  DesktopPath: string;
  ShortcutPath: string;
begin
  Result := '';
  DesktopPath := ExpandConstant('{autodesktop}');
  ShortcutPath := AddBackslash(DesktopPath) + ExpandConstant('{#AppName}') + '.lnk';
  GDesktopIconExists := FileExists(ShortcutPath);

  if GDesktopIconExists and (IsTaskSelected('desktopicon') = False) then
    WizardSelectTasks('desktopicon');

  // Ensure running Osmium.exe & OsmiumSvc are closed even if wpReady was skipped (upgrade/silent)
  ForceStopRunningOsmium();

  // If wpReady was skipped (upgrade/silent), silently verify WebView2 without blocking UI
  if GIsUpgrade or WizardSilent then
    EnsureWebView2Installed(True);
end;

procedure ApplyCustomFontToControl(C: TControl);
var
  I: Integer;
  F: string;
begin
  F := '{#FontName}';
  if C is TLabel             then TLabel(C).Font.Name := F
  else if C is TNewStaticText then TNewStaticText(C).Font.Name := F
  else if C is TNewCheckListBox then TNewCheckListBox(C).Font.Name := F
  else if C is TNewListBox    then TNewListBox(C).Font.Name := F
  else if C is TNewMemo       then TNewMemo(C).Font.Name := F
  else if C is TNewEdit       then TNewEdit(C).Font.Name := F
  else if C is TNewComboBox   then TNewComboBox(C).Font.Name := F
  else if C is TNewCheckBox   then TNewCheckBox(C).Font.Name := F
  else if C is TNewRadioButton then TNewRadioButton(C).Font.Name := F
  else if C is TNewButton     then TNewButton(C).Font.Name := F
  else if C is TButton        then TButton(C).Font.Name := F
  else if C is TNewProgressBar then
  else if C is TForm          then TForm(C).Font.Name := F;

  if C is TWinControl then
    for I := 0 to TWinControl(C).ControlCount - 1 do
      ApplyCustomFontToControl(TWinControl(C).Controls[I]);
end;

procedure InitializeWizard;
begin
  DownloadPage := CreateDownloadPage(SetupMessage(msgWizardPreparing), SetupMessage(msgPreparingDesc), nil);
  ApplyCustomFontToControl(WizardForm);
end;

procedure InitializeUninstallProgressForm;
begin
  ApplyCustomFontToControl(UninstallProgressForm);
end;

procedure RegisterPreviousData(PreviousDataKey: Integer);
begin
  if IsTaskSelected('desktopicon') then
    SetPreviousData(PreviousDataKey, 'desktopicon', '1')
  else
    SetPreviousData(PreviousDataKey, 'desktopicon', '0');

  if IsTaskSelected('autostart') then
    SetPreviousData(PreviousDataKey, 'autostart', '1')
  else
    SetPreviousData(PreviousDataKey, 'autostart', '0');

  if IsTaskSelected('installdrivers') then
    SetPreviousData(PreviousDataKey, 'installdrivers', '1')
  else
    SetPreviousData(PreviousDataKey, 'installdrivers', '0');
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usUninstall then
    RegDeleteValue(HKCU, 'Software\Microsoft\Windows\CurrentVersion\Run', '{#AppName}');
end;
