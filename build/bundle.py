import base64, io, re, os
from PIL import Image
HERE=os.path.dirname(os.path.abspath(__file__))
R=os.path.join(os.path.dirname(HERE),'')   # repo root
OUT=HERE
s=open(R+'IT-HelpDeskPro.ps1',encoding='utf-8-sig').read()
stor=open(R+'Core/Storage.ps1',encoding='utf-8-sig').read()
xaml=open(R+'UI/MainWindow.xaml',encoding='utf-8-sig').read()
assert "'@" not in xaml.replace("\r","") or True
assert "\n'@" not in xaml

# logo -> embedded base64 (256px) and .ico
im=Image.open(R+'Assets/Logo.png').convert('RGBA')
buf=io.BytesIO(); im.resize((256,256),Image.LANCZOS).save(buf,'PNG',optimize=True)
b64=base64.b64encode(buf.getvalue()).decode()
im.save(os.path.join(OUT,'Logo.ico'),sizes=[(16,16),(32,32),(48,48),(64,64),(128,128),(256,256)])

# 1. exe / script location
old="""if ([string]::IsNullOrWhiteSpace($script:AppRoot)) {
    if ($MyInvocation.MyCommand.Path) {"""
new="""# When compiled to .exe (ps2exe) there is no script path: use the folder of the exe.
$script:ExePath = $null
if ([string]::IsNullOrWhiteSpace($script:SelfPath)) {
    try {
        $ProcPath = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        if ($ProcPath -and ([IO.Path]::GetFileNameWithoutExtension($ProcPath) -notin @('powershell', 'pwsh', 'powershell_ise'))) {
            $script:ExePath = $ProcPath
            $script:AppRoot = Split-Path -Parent $ProcPath
        }
    } catch { }
}

if ([string]::IsNullOrWhiteSpace($script:AppRoot)) {
    if ($MyInvocation.MyCommand.Path) {"""
assert old in s; s=s.replace(old,new,1)

# 2. inline storage
a=s.index("$StorageModule = Join-Path $script:AppRoot 'Core\\Storage.ps1'")
b=s.index(". $StorageModule")+len(". $StorageModule")
stor2=stor.replace("$Script:AppStorageBase = $null","$Script:AppStorageBase = $null\n$Script:AppDefaultPortable = $true   # single-file edition: data is kept next to the program",1)
old_flag="    if (-not (Test-Path -LiteralPath $Flag -PathType Leaf)) { return $LocalBase }"
assert old_flag in stor2
stor2=stor2.replace(old_flag,"    if (-not $Script:AppDefaultPortable -and -not (Test-Path -LiteralPath $Flag -PathType Leaf)) { return $LocalBase }",1)
s=s[:a]+"# ---- Embedded storage module ----\n"+stor2+"\n# ---- end storage module ----\n"+s[b:]

# 2b. inline the extra modules (loader block in the main script -> file content)
for mod in ('SafeMode','NavTools','AdminTools','BuiltinCommands','DeviceSerial','DeviceTester','DeviceTesterUI','Theme','Branding','Updates'):
    a=s.index("$%sModule = Join-Path $script:AppRoot 'Core\\%s.ps1'"%(mod,mod))
    b=s.index(". $%sModule"%mod)+len(". $%sModule"%mod)
    code=open(R+'Core/%s.ps1'%mod,encoding='utf-8-sig').read()
    s=s[:a]+"# ---- Embedded %s module ----\n"%mod+code+"\n# ---- end %s module ----\n"%mod+s[b:]

# 3. XAML embedded
a=s.index("    $XamlPath = Join-Path $script:AppRoot 'UI\\MainWindow.xaml'")
b=s.index("    $Reader = New-Object System.Xml.XmlNodeReader")
s=s[:a]+"    $XamlText = @'\n"+xaml.rstrip()+"\n'@\n\n"+s[b:]

# 4. logo embedded
a=s.index("    # ---- logo ----")
b=s.index("    # ---- initial values ----")
logo="""    # ---- logo (embedded in the file) ----
    try {
        $LogoBytes = [Convert]::FromBase64String($script:LogoBase64)
        $Stream = New-Object System.IO.MemoryStream (, $LogoBytes)

        $Bitmap = New-Object System.Windows.Media.Imaging.BitmapImage
        $Bitmap.BeginInit()
        $Bitmap.StreamSource = $Stream
        $Bitmap.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $Bitmap.EndInit()
        $Bitmap.Freeze()
        $Stream.Dispose()

        if ($script:UI.ContainsKey('imgLogo')) { $script:UI.imgLogo.Source = $Bitmap }
        $script:Window.Icon = $Bitmap
    }
    catch { Write-AppLog -Level WARN -Source 'Startup' -Message ('Logo not loaded: ' + $_.Exception.Message) }

"""
s=s[:a]+logo+s[b:]
# logo data defined at top of Start-ITHelpDeskApp's file scope
cat=open(R+'Core/Catalog.json',encoding='utf-8-sig').read()
assert "\n'@" not in cat
bcmd=open(R+'Core/BuiltinCommands.json',encoding='utf-8-sig').read()
assert "\n'@" not in bcmd
lang=open(R+'Core/Lang.ar.json',encoding='utf-8-sig').read()
assert "\n'@" not in lang
s=s.replace("function Start-ITHelpDeskApp {","$script:LogoBase64 = '"+b64+"'\n\n$script:CatalogJson = @'\n"+cat+"\n'@\n\n$script:BuiltinCommandsJson = @'\n"+bcmd+"\n'@\n\n$script:BrandSealExpected = '"+'0'*64+"'\n\n$script:LangJsonB64 = '"+base64.b64encode(lang.encode('utf-8')).decode()+"'\n\nfunction Start-ITHelpDeskApp {",1)

# 5. restart as admin for exe
old="""function Restart-AsAdministrator {
    if ([string]::IsNullOrWhiteSpace($script:SelfPath)) {"""
new="""function Restart-AsAdministrator {
    if ($script:ExePath) {
        try {
            Start-Process -FilePath $script:ExePath -Verb RunAs -ErrorAction Stop
            $script:Window.Close()
        }
        catch { Show-AppMessage ('Elevation was cancelled or failed.' + "`\n" + $_.Exception.Message) 'Administrator' 'Warning' }
        return
    }

    if ([string]::IsNullOrWhiteSpace($script:SelfPath)) {"""
new=new.replace("`\\n","`n")
assert old in s; s=s.replace(old,new,1)
s=s.replace("# Portable Edition","# Portable Edition - single file",1)
s=s.replace('\ufeff','')   # no BOM character may stay inside the text: a second BOM before #Requires makes it a command name
open(os.path.join(OUT,'IT-HelpDeskPro-Single.ps1'),'w',encoding='utf-8-sig').write(s)
print(len(s))
# 6. seal the brand (name, credit, logo, founder elements): the program checks this at startup
import sys; sys.path.insert(0, HERE)
import brandseal
brandseal.reseal_bundle()
open(R+'Core/BrandSeal.txt','w',encoding='ascii',newline='').write(brandseal.source_seal()+'\n')
