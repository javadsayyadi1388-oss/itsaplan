; Itsaplan all-in-one Windows installer (Inno Setup 6)
#define AppName "Itsaplan"
#define AppVersion "2.2.0"
[Setup]
AppId={{8F3A2C41-itsaplan-windows}
AppName={#AppName}
AppVersion={#AppVersion}
DefaultDirName={autopf}\Itsaplan
DefaultGroupName=Itsaplan
OutputDir=..\dist
OutputBaseFilename=Itsaplan-Setup-{#AppVersion}
Compression=lzma2/ultra64
SolidCompression=yes
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
PrivilegesRequired=lowest
LicenseFile=..\LICENSE
WizardStyle=modern
[Files]
Source: "..\dist\Itsaplan\*"; DestDir: "{app}"; Flags: recursesubdirs createallsubdirs ignoreversion
[Icons]
Name: "{group}\Itsaplan"; Filename: "{app}\Itsaplan.bat"; WorkingDir: "{app}"
Name: "{autodesktop}\Itsaplan"; Filename: "{app}\Itsaplan.bat"; WorkingDir: "{app}"
[Run]
Filename: "{app}\Itsaplan.bat"; Description: "Start Itsaplan"; Flags: postinstall nowait skipifsilent
