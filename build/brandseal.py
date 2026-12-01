"""Brand seal: SHA256 over the fixed name, founder credit, logo bytes and the founder elements of the window file.

  python build/brandseal.py            writes Core/BrandSeal.txt (source mode; logo = Assets/Logo.png)
  python build/brandseal.py --bundle   re-seals build/IT-HelpDeskPro-Single.ps1 (logo = the one embedded in it)

The same text is built by Get-BrandSealText in Core/Branding.ps1; tests/Check-Static.ps1 checks both agree.
Run this (or build/bundle.py, which calls it) after ANY change to the name, the credit, the logo or those window elements.
"""
import base64, hashlib, os, re, sys

HERE = os.path.dirname(os.path.abspath(__file__))
R = os.path.dirname(HERE) + os.sep
TAG = re.compile(r'<[A-Za-z]+\s[^>]*?x:Name="(cardFounder|imgFounderMark|imgFounderWatermark|txtFounderCard|txtFounderCredit|txtBrandTitle)"[^>]*>')


def const(src, name):
    m = re.search(r"^\$script:%s\s*=\s*'([^']*)'" % name, src, re.M)
    assert m, name
    return m.group(1)


def seal(xaml, logo_bytes):
    src = open(R + 'Core/Branding.ps1', encoding='utf-8-sig').read()
    found = {}
    for m in TAG.finditer(xaml):
        found[m.group(1)] = re.sub(r'\s+', ' ', m.group(0)).strip()
    tags = '|'.join(found[k] for k in sorted(found))
    text = 'v1|%s|%s|%s|%s|%s|%s' % (const(src, 'FounderName'), const(src, 'FounderRole'), const(src, 'BrandDisplayName'),
                                    const(src, 'BrandWindowTitle'), hashlib.sha256(logo_bytes).hexdigest(), tags)
    return hashlib.sha256(text.encode('utf-8')).hexdigest()


def xaml_text():
    return open(R + 'UI/MainWindow.xaml', encoding='utf-8-sig').read()


def source_seal():
    return seal(xaml_text(), open(R + 'Assets/Logo.png', 'rb').read())


def reseal_bundle(path=None):
    path = path or HERE + os.sep + 'IT-HelpDeskPro-Single.ps1'
    s = open(path, encoding='utf-8', newline='').read()
    m = re.search(r"^\$script:LogoBase64 = '([A-Za-z0-9+/=]+)'", s, re.M)
    assert m, 'logo line not found'
    value = seal(xaml_text(), base64.b64decode(m.group(1)))
    s, n = re.subn(r"^\$script:BrandSealExpected = '[0-9a-f]*'", "$script:BrandSealExpected = '%s'" % value, s, flags=re.M)
    assert n == 1, 'seal line not found in the bundle'
    open(path, 'w', encoding='utf-8', newline='').write(s)
    return value


if __name__ == '__main__':
    if '--bundle' in sys.argv:
        print('bundle seal', reseal_bundle())
    else:
        v = source_seal()
        open(R + 'Core/BrandSeal.txt', 'w', encoding='ascii', newline='').write(v + '\n')
        print('source seal', v)
