; Official Inno Setup 6 Script for RMN-Player (Windows x64)
; Compiled in GitHub Actions via ISCC.exe /DMyAppVersion=<version> packaging\windows\rmn-player.iss

#ifndef MyAppVersion
  #define MyAppVersion "3.0.0"
#endif

#define MyAppName "RMN-Player"
#define MyAppPublisher "RMNO21"
#define MyAppURL "https://github.com/RMNO21/RMN_Player"
#define MyAppExeName "mpv.exe"

[Setup]
AppId={{8F54B27A-9E3A-4C6B-B6B2-7A4D53C9E210}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher={#MyAppPublisher}
AppPublisherURL={#MyAppURL}
AppSupportURL={#MyAppURL}/issues
AppUpdatesURL={#MyAppURL}/releases/latest
DefaultDirName={localappdata}\{#MyAppName}
DefaultGroupName={#MyAppName}
DisableDirPage=no
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
OutputDir=..\..\dist
OutputBaseFilename=RMN-Player-Setup-v{#MyAppVersion}-win64
SetupIconFile=..\..\config\rmn-icon.ico
UninstallDisplayIcon={app}\rmn-icon.ico
Compression=lzma2/normal
SolidCompression=yes
WizardStyle=modern
ArchitecturesInstallIn64BitMode=x64compatible
ChangesAssociations=yes

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "Create a &desktop shortcut"; GroupDescription: "Additional options:"
Name: "setdefault"; Description: "Set {#MyAppName} as the &default media player (.mkv, .mp4, .avi, .webm, .mp3, ...)"; GroupDescription: "File associations:"

[Files]
Source: "..\..\player\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "..\..\config\rmn-icon.ico"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\..\config\*"; DestDir: "{userappdata}\{#MyAppName}"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "..\..\update-rmn.ps1"; DestDir: "{userappdata}\{#MyAppName}"; Flags: ignoreversion
Source: "..\..\version.json"; DestDir: "{userappdata}\{#MyAppName}"; Flags: ignoreversion

[Icons]
Name: "{group}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; Parameters: "--config-dir=""{userappdata}\{#MyAppName}"" --idle=yes"; IconFilename: "{app}\rmn-icon.ico"
Name: "{group}\Uninstall {#MyAppName}"; Filename: "{uninstallexe}"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; Parameters: "--config-dir=""{userappdata}\{#MyAppName}"" --idle=yes"; IconFilename: "{app}\rmn-icon.ico"; Tasks: desktopicon

[Registry]
; ProgID & Capabilities
Root: HKCU; Subkey: "Software\Classes\RMNPlayer.Media"; ValueType: string; ValueName: ""; ValueData: "{#MyAppName} Media File"; Flags: uninsdeletekey; Tasks: setdefault
Root: HKCU; Subkey: "Software\Classes\RMNPlayer.Media\DefaultIcon"; ValueType: string; ValueName: ""; ValueData: "{app}\rmn-icon.ico,0"; Tasks: setdefault
Root: HKCU; Subkey: "Software\Classes\RMNPlayer.Media\shell\open\command"; ValueType: string; ValueName: ""; ValueData: """{app}\{#MyAppExeName}"" --config-dir=""{userappdata}\{#MyAppName}"" ""%1"""; Tasks: setdefault

Root: HKCU; Subkey: "Software\RMN-Player\Capabilities"; ValueType: string; ValueName: "ApplicationName"; ValueData: "{#MyAppName}"; Flags: uninsdeletekey; Tasks: setdefault
Root: HKCU; Subkey: "Software\RMN-Player\Capabilities"; ValueType: string; ValueName: "ApplicationDescription"; ValueData: "High-performance OLED-tuned media player with Home Dashboard & Online Archive"; Tasks: setdefault
Root: HKCU; Subkey: "Software\RegisteredApplications"; ValueType: string; ValueName: "{#MyAppName}"; ValueData: "Software\RMN-Player\Capabilities"; Flags: uninsdeletevalue; Tasks: setdefault

; Video associations
Root: HKCU; Subkey: "Software\Classes\.mkv\OpenWithProgids"; ValueType: string; ValueName: "RMNPlayer.Media"; ValueData: ""; Flags: uninsdeletevalue; Tasks: setdefault
Root: HKCU; Subkey: "Software\Classes\.mp4\OpenWithProgids"; ValueType: string; ValueName: "RMNPlayer.Media"; ValueData: ""; Flags: uninsdeletevalue; Tasks: setdefault
Root: HKCU; Subkey: "Software\Classes\.avi\OpenWithProgids"; ValueType: string; ValueName: "RMNPlayer.Media"; ValueData: ""; Flags: uninsdeletevalue; Tasks: setdefault
Root: HKCU; Subkey: "Software\Classes\.mov\OpenWithProgids"; ValueType: string; ValueName: "RMNPlayer.Media"; ValueData: ""; Flags: uninsdeletevalue; Tasks: setdefault
Root: HKCU; Subkey: "Software\Classes\.webm\OpenWithProgids"; ValueType: string; ValueName: "RMNPlayer.Media"; ValueData: ""; Flags: uninsdeletevalue; Tasks: setdefault
Root: HKCU; Subkey: "Software\Classes\.wmv\OpenWithProgids"; ValueType: string; ValueName: "RMNPlayer.Media"; ValueData: ""; Flags: uninsdeletevalue; Tasks: setdefault
Root: HKCU; Subkey: "Software\Classes\.flv\OpenWithProgids"; ValueType: string; ValueName: "RMNPlayer.Media"; ValueData: ""; Flags: uninsdeletevalue; Tasks: setdefault
Root: HKCU; Subkey: "Software\Classes\.m4v\OpenWithProgids"; ValueType: string; ValueName: "RMNPlayer.Media"; ValueData: ""; Flags: uninsdeletevalue; Tasks: setdefault
Root: HKCU; Subkey: "Software\Classes\.ts\OpenWithProgids"; ValueType: string; ValueName: "RMNPlayer.Media"; ValueData: ""; Flags: uninsdeletevalue; Tasks: setdefault

; Audio associations
Root: HKCU; Subkey: "Software\Classes\.mp3\OpenWithProgids"; ValueType: string; ValueName: "RMNPlayer.Media"; ValueData: ""; Flags: uninsdeletevalue; Tasks: setdefault
Root: HKCU; Subkey: "Software\Classes\.flac\OpenWithProgids"; ValueType: string; ValueName: "RMNPlayer.Media"; ValueData: ""; Flags: uninsdeletevalue; Tasks: setdefault
Root: HKCU; Subkey: "Software\Classes\.wav\OpenWithProgids"; ValueType: string; ValueName: "RMNPlayer.Media"; ValueData: ""; Flags: uninsdeletevalue; Tasks: setdefault
Root: HKCU; Subkey: "Software\Classes\.ogg\OpenWithProgids"; ValueType: string; ValueName: "RMNPlayer.Media"; ValueData: ""; Flags: uninsdeletevalue; Tasks: setdefault
Root: HKCU; Subkey: "Software\Classes\.opus\OpenWithProgids"; ValueType: string; ValueName: "RMNPlayer.Media"; ValueData: ""; Flags: uninsdeletevalue; Tasks: setdefault
Root: HKCU; Subkey: "Software\Classes\.m4a\OpenWithProgids"; ValueType: string; ValueName: "RMNPlayer.Media"; ValueData: ""; Flags: uninsdeletevalue; Tasks: setdefault

; Capabilities\FileAssociations for Windows Default Apps picker
Root: HKCU; Subkey: "Software\RMN-Player\Capabilities\FileAssociations"; ValueType: string; ValueName: ".mkv"; ValueData: "RMNPlayer.Media"; Tasks: setdefault
Root: HKCU; Subkey: "Software\RMN-Player\Capabilities\FileAssociations"; ValueType: string; ValueName: ".mp4"; ValueData: "RMNPlayer.Media"; Tasks: setdefault
Root: HKCU; Subkey: "Software\RMN-Player\Capabilities\FileAssociations"; ValueType: string; ValueName: ".avi"; ValueData: "RMNPlayer.Media"; Tasks: setdefault
Root: HKCU; Subkey: "Software\RMN-Player\Capabilities\FileAssociations"; ValueType: string; ValueName: ".mov"; ValueData: "RMNPlayer.Media"; Tasks: setdefault
Root: HKCU; Subkey: "Software\RMN-Player\Capabilities\FileAssociations"; ValueType: string; ValueName: ".webm"; ValueData: "RMNPlayer.Media"; Tasks: setdefault
Root: HKCU; Subkey: "Software\RMN-Player\Capabilities\FileAssociations"; ValueType: string; ValueName: ".wmv"; ValueData: "RMNPlayer.Media"; Tasks: setdefault
Root: HKCU; Subkey: "Software\RMN-Player\Capabilities\FileAssociations"; ValueType: string; ValueName: ".flv"; ValueData: "RMNPlayer.Media"; Tasks: setdefault
Root: HKCU; Subkey: "Software\RMN-Player\Capabilities\FileAssociations"; ValueType: string; ValueName: ".m4v"; ValueData: "RMNPlayer.Media"; Tasks: setdefault
Root: HKCU; Subkey: "Software\RMN-Player\Capabilities\FileAssociations"; ValueType: string; ValueName: ".ts"; ValueData: "RMNPlayer.Media"; Tasks: setdefault
Root: HKCU; Subkey: "Software\RMN-Player\Capabilities\FileAssociations"; ValueType: string; ValueName: ".mp3"; ValueData: "RMNPlayer.Media"; Tasks: setdefault
Root: HKCU; Subkey: "Software\RMN-Player\Capabilities\FileAssociations"; ValueType: string; ValueName: ".flac"; ValueData: "RMNPlayer.Media"; Tasks: setdefault
Root: HKCU; Subkey: "Software\RMN-Player\Capabilities\FileAssociations"; ValueType: string; ValueName: ".wav"; ValueData: "RMNPlayer.Media"; Tasks: setdefault
Root: HKCU; Subkey: "Software\RMN-Player\Capabilities\FileAssociations"; ValueType: string; ValueName: ".ogg"; ValueData: "RMNPlayer.Media"; Tasks: setdefault
Root: HKCU; Subkey: "Software\RMN-Player\Capabilities\FileAssociations"; ValueType: string; ValueName: ".opus"; ValueData: "RMNPlayer.Media"; Tasks: setdefault
Root: HKCU; Subkey: "Software\RMN-Player\Capabilities\FileAssociations"; ValueType: string; ValueName: ".m4a"; ValueData: "RMNPlayer.Media"; Tasks: setdefault

[Run]
Filename: "{app}\{#MyAppExeName}"; Parameters: "--config-dir=""{userappdata}\{#MyAppName}"" --idle=yes"; Description: "Launch {#MyAppName}"; Flags: nowait postinstall skipifsilent

[Code]
procedure CurStepChanged(CurStep: TSetupStep);
var
  ThumbfastConf: string;
  AppExe: string;
  Content: string;
begin
  if CurStep = ssPostInstall then
  begin
    AppExe := ExpandConstant('{app}\{#MyAppExeName}');
    ThumbfastConf := ExpandConstant('{userappdata}\{#MyAppName}\script-opts\thumbfast.conf');
    Content :=
      '# thumbfast.conf - Optimized thumbnail preview' + #13#10 +
      'spawn_first=no' + #13#10 +
      'direct_io=yes' + #13#10 +
      'max_height=160' + #13#10 +
      'max_width=160' + #13#10 +
      'hwdec=no' + #13#10 +
      'network=yes' + #13#10 +
      'audio=yes' + #13#10 +
      'quit_after_inactivity=30' + #13#10 +
      'tone_mapping=auto' + #13#10 +
      'mpv_path=' + AppExe + #13#10;
    SaveStringToFile(ThumbfastConf, Content, False);
    ForceDirectories(ExpandConstant('{userappdata}\{#MyAppName}\watch_later'));
    ForceDirectories(ExpandConstant('{userappdata}\{#MyAppName}\temp_stream_cache'));
    ForceDirectories(ExpandConstant('{userappdata}\{#MyAppName}\subtitles'));
    ForceDirectories(ExpandConstant('{userappdata}\{#MyAppName}\archive_cache'));
  end;
end;
