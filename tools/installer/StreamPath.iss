[Setup]
AppId={{B71DF9AF-23E5-4C52-9ADB-D465BE79F50E}
AppName=StreamPath
AppVersion={#AppVersion}
AppVerName=StreamPath {#DisplayVersion}
AppPublisher=Yufuxk
AppPublisherURL=https://github.com/Yufuxk/StreamPath-OpenList-MPV-Linker
AppSupportURL=https://github.com/Yufuxk/StreamPath-OpenList-MPV-Linker/issues
DefaultDirName={localappdata}\Programs\StreamPath
DefaultGroupName=StreamPath
DisableProgramGroupPage=yes
AllowNoIcons=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64
ArchitecturesInstallIn64BitMode=x64
MinVersion=10.0
OutputDir={#OutputDir}
OutputBaseFilename={#OutputName}
VersionInfoVersion={#WindowsVersion}
SetupIconFile=..\..\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\streampath.exe
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
CloseApplications=no
RestartApplications=no
AppMutex={code:ApplicationMutex}
Uninstallable=not IsStaging
CreateUninstallRegKey=not IsStaging
UninstallFilesDir={app}
UsePreviousAppDir=yes
#ifdef CliDir
ChangesEnvironment=yes
#endif

[Languages]
Name: "en"; MessagesFile: "compiler:Default.isl"
Name: "zh_CN"; MessagesFile: "languages\ChineseSimplified.isl"
Name: "zh_TW"; MessagesFile: "languages\ChineseTraditional.isl"
Name: "ja"; MessagesFile: "compiler:Languages\Japanese.isl"

[CustomMessages]
en.EmptyDirectory=Choose an empty installation directory.
en.PortableDirectory=Choose a separate installation directory. This directory contains a portable StreamPath copy.
en.NewerInstalled=A newer StreamPath version is already installed. Downgrading is not supported.
en.MarkerFailure=Could not write the StreamPath installation marker.
zh_CN.EmptyDirectory=请选择空的安装目录。
zh_CN.PortableDirectory=此目录包含 StreamPath 便携版，请选择其他安装目录。
zh_CN.NewerInstalled=已安装更高版本的 StreamPath，不支持降级安装。
zh_CN.MarkerFailure=无法写入 StreamPath 安装标记。
zh_TW.EmptyDirectory=請選擇空的安裝目錄。
zh_TW.PortableDirectory=此目錄包含 StreamPath 可攜版，請選擇其他安裝目錄。
zh_TW.NewerInstalled=已安裝更高版本的 StreamPath，不支援降級安裝。
zh_TW.MarkerFailure=無法寫入 StreamPath 安裝標記。
ja.EmptyDirectory=空のインストール先を選択してください。
ja.PortableDirectory=このフォルダーには StreamPath のポータブル版があります。別のインストール先を選択してください。
ja.NewerInstalled=新しいバージョンの StreamPath がインストールされています。ダウングレードには対応していません。
ja.MarkerFailure=StreamPath のインストールマーカーを書き込めませんでした。
#ifdef CliDir
en.CliPath=Add StreamPath CLI to the current user's PATH
zh_CN.CliPath=将 StreamPath CLI 添加到当前用户的 PATH
zh_TW.CliPath=將 StreamPath CLI 新增至目前使用者的 PATH
ja.CliPath=現在のユーザーの PATH に StreamPath CLI を追加
en.CliPathFailure=Could not update the current user's PATH.
zh_CN.CliPathFailure=无法更新当前用户的 PATH。
zh_TW.CliPathFailure=無法更新目前使用者的 PATH。
ja.CliPathFailure=現在のユーザーの PATH を更新できませんでした。
#endif

[Tasks]
Name: desktopicon; Description: "{cm:CreateDesktopIcon}"; Flags: unchecked
#ifdef CliDir
Name: clipath; Description: "{cm:CliPath}"; Flags: unchecked; Check: not IsStaging
#endif

[Files]
#ifdef ProgramManifest
Source: "{#SourceDir}\*"; DestDir: "{app}"; Excludes: "*.pdb,streampath-installed,stream_path_data\*,stream-path.exe,spc.exe,streampath_cli.dll,streampath-mcp.exe,\cli\*,\mcp\*,\streampath-release.json"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "{#ProgramManifest}"; DestDir: "{app}"; DestName: "streampath-release.json"; Flags: ignoreversion
#else
Source: "{#SourceDir}\*"; DestDir: "{app}"; Excludes: "*.pdb,streampath-installed,stream_path_data\*,stream-path.exe,spc.exe,streampath_cli.dll,streampath-mcp.exe,\cli\*,\mcp\*"; Flags: ignoreversion recursesubdirs createallsubdirs
#endif
#ifdef CliDir
Source: "{#CliDir}\stream-path.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#CliDir}\spc.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#CliDir}\streampath_cli.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#CliDir}\docs\*"; DestDir: "{app}\cli\docs"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "{#CliDir}\licenses\*"; DestDir: "{app}\cli\licenses"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "{#CliDir}\dependencies.json"; DestDir: "{app}\cli"; Flags: ignoreversion
Source: "{#CliDir}\sbom.cdx.json"; DestDir: "{app}\cli"; Flags: ignoreversion
#ifdef IncludeMcp
Source: "{#CliDir}\streampath-mcp.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#CliDir}\mcp\*"; DestDir: "{app}\mcp"; Flags: ignoreversion recursesubdirs createallsubdirs
#endif
#endif

[Icons]
Name: "{autoprograms}\StreamPath"; Filename: "{app}\streampath.exe"; WorkingDir: "{app}"; Check: not IsStaging and not WizardNoIcons
Name: "{autodesktop}\StreamPath"; Filename: "{app}\streampath.exe"; WorkingDir: "{app}"; Tasks: desktopicon; Check: not IsStaging

[Run]
Filename: "{app}\streampath.exe"; Description: "{cm:LaunchProgram,StreamPath}"; Flags: nowait postinstall skipifsilent; Check: not IsStaging

[Code]
function IsStaging: Boolean;
begin
  Result := ExpandConstant('{param:STREAMPATH-STAGE|0}') = '1';
end;

function ApplicationMutex(Param: String): String;
begin
  if IsStaging then Result := ''
  else Result := 'Local\StreamPath.SingleInstance';
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  AppDir, ExistingExe: String;
  OldMS, OldLS, NewMS, NewLS: Cardinal;
  Existing: TFindRec;
begin
  Result := '';
  if IsStaging then Exit;
  AppDir := ExpandConstant('{app}');
  ExistingExe := AppDir + '\streampath.exe';
  if not FileExists(ExistingExe) and DirExists(AppDir) then begin
    if FindFirst(AppDir + '\*', Existing) then begin
      try
        repeat
          if (Existing.Name <> '.') and (Existing.Name <> '..') then begin
            Result := CustomMessage('EmptyDirectory');
            Exit;
          end;
        until not FindNext(Existing);
      finally
        FindClose(Existing);
      end;
    end;
  end;
  if FileExists(ExistingExe) and not FileExists(AppDir + '\streampath-installed') then begin
    Result := CustomMessage('PortableDirectory');
    Exit;
  end;
  if FileExists(ExistingExe) and GetVersionNumbers(ExistingExe, OldMS, OldLS) then begin
    if GetVersionNumbers(ExpandConstant('{srcexe}'), NewMS, NewLS) then
      if (OldMS > NewMS) or ((OldMS = NewMS) and (OldLS > NewLS)) then
        Result := CustomMessage('NewerInstalled');
  end;
end;

#ifdef CliDir
function ChangeCliPath(Remove: Boolean): Boolean;
var
  AppDir, Marker, UserPath, Entry, DelimitedPath, Prefix, Suffix: String;
  MarkerState: AnsiString;
  PathExisted: Boolean;
  Start, EndSeparator: Integer;
begin
  Result := False;
  AppDir := ExpandConstant('{app}');
  Marker := ExpandConstant('{app}\streampath-cli-path');
  UserPath := '';
  PathExisted := RegValueExists(HKCU, 'Environment', 'Path');
  if PathExisted then
    if not RegQueryStringValue(HKCU, 'Environment', 'Path', UserPath) then Exit;
  DelimitedPath := UserPath + ';';
  Start := 1;
  EndSeparator := Pos(';', DelimitedPath);
  while EndSeparator > 0 do begin
    Entry := Trim(Copy(DelimitedPath, 1, EndSeparator - 1));
    if CompareText(RemoveBackslashUnlessRoot(Entry), AppDir) = 0 then begin
      Result := True;
      if Remove and FileExists(Marker) then begin
        Prefix := Copy(UserPath, 1, Start - 1);
        Suffix := Copy(UserPath, Start + EndSeparator, Length(UserPath));
        if (Suffix = '') and (Start + EndSeparator > Length(UserPath)) then
          Prefix := Copy(Prefix, 1, Length(Prefix) - 1);
        if (Prefix + Suffix = '') and LoadStringFromFile(Marker, MarkerState) and
            (MarkerState = 'path-absent') then
          Result := RegDeleteValue(HKCU, 'Environment', 'Path')
        else
          Result := RegWriteExpandStringValue(HKCU, 'Environment', 'Path', Prefix + Suffix);
        if Result then DeleteFile(Marker);
      end;
      Exit;
    end;
    Start := Start + EndSeparator;
    Delete(DelimitedPath, 1, EndSeparator);
    EndSeparator := Pos(';', DelimitedPath);
  end;
  Result := True;
  if Remove then begin
    if FileExists(Marker) then DeleteFile(Marker);
  end else begin
    if UserPath <> '' then UserPath := UserPath + ';';
    MarkerState := '';
    if not PathExisted then MarkerState := 'path-absent';
    Result := SaveStringToFile(Marker, MarkerState, False);
    if Result then begin
      Result := RegWriteExpandStringValue(HKCU, 'Environment', 'Path', UserPath + AppDir);
      if not Result then DeleteFile(Marker);
    end;
  end;
end;
#endif

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if (CurStep = ssPostInstall) and not IsStaging then begin
    if not SaveStringToFile(ExpandConstant('{app}\streampath-installed'), '', False) then
      RaiseException(CustomMessage('MarkerFailure'));
#ifdef CliDir
    if WizardIsTaskSelected('clipath') and not ChangeCliPath(False) then
      RaiseException(CustomMessage('CliPathFailure'));
#endif
  end;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usUninstall then begin
#ifdef CliDir
    if not ChangeCliPath(True) then Log('Could not remove the CLI PATH entry.');
#endif
    DeleteFile(ExpandConstant('{app}\streampath-installed'));
  end;
end;
