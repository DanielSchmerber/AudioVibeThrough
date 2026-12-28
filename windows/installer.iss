; Inno Setup script. After "flutter build windows --release":
;   ISCC /DAppVersion=1.0.0 windows\installer.iss
#ifndef AppVersion
  #define AppVersion "0.0.0"
#endif

[Setup]
; Keep AppId unchanged so new versions upgrade existing installs.
AppId={{7B0D5F0E-3C55-4E0B-9A57-2D1C6E8F4A13}
AppName=AudioVibeThrough
AppVersion={#AppVersion}
DefaultDirName={autopf}\AudioVibeThrough
DisableProgramGroupPage=yes
; Per-user install, so no administrator rights are needed.
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
SetupIconFile=runner\resources\app_icon.ico
UninstallDisplayIcon={app}\audiovibethrough.exe
OutputDir=..\build\installer
OutputBaseFilename=AudioVibeThrough-Setup
Compression=lzma2
SolidCompression=yes
WizardStyle=modern

[Tasks]
Name: desktopicon; Description: "{cm:CreateDesktopIcon}"; Flags: unchecked

[Files]
Source: "..\build\windows\x64\runner\Release\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\AudioVibeThrough"; Filename: "{app}\audiovibethrough.exe"
Name: "{autodesktop}\AudioVibeThrough"; Filename: "{app}\audiovibethrough.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\audiovibethrough.exe"; Description: "{cm:LaunchProgram,AudioVibeThrough}"; Flags: nowait postinstall skipifsilent
