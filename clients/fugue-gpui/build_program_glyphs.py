"""Build Windows tile and header sprites from Fugue's compressed ProgramGlyphs.
Run after cargo build from this crate with Pillow, pillow-heif and pypdfium2 installed.
See shared/resources/ProgramGlyphs/NOTICE.md for resource provenance.
"""
from io import BytesIO
import json
from pathlib import Path
import struct
import subprocess
import tempfile

from PIL import Image, ImageColor, ImageDraw, ImageChops, ImageFilter
import pypdfium2
from pillow_heif import register_heif_opener

ROOT = Path(__file__).resolve().parent
GLYPHS = ROOT.parents[1] / 'shared/resources/ProgramGlyphs'
SIDE = 60
SCALE = 5
PIXELS = 24 * SCALE
RESAMPLE = Image.Resampling.LANCZOS


def unpack():
    # Reuse the lzfse_rust dependency already built with the client.
    library = max((ROOT / 'target/debug').rglob('liblzfse_rust-*.rlib'), key=lambda p: p.stat().st_mtime)
    with tempfile.TemporaryDirectory() as tmp:
        tool = Path(tmp) / 'decode.exe'
        subprocess.run(['rustc', '--edition', '2021', '-', '--extern', f'lzfse_rust={library}', '-o', tool],
                       input=b'fn main(){let mut out=Vec::new();lzfse_rust::decode_bytes(&std::fs::read(std::env::args().nth(1).unwrap()).unwrap(),&mut out).unwrap();std::io::Write::write_all(&mut std::io::stdout(),&out).unwrap();}', check=True)
        def decode(name):
            return subprocess.check_output([tool, GLYPHS / (name + '.lzfse')])
        data = decode('glyphs.pack')
        catalogs = [json.loads(decode(name)) for name in ('catalog.json', 'fugue-catalog.json')]
    magic, version, count = struct.unpack_from('<4sHH', data)
    assert magic == b'FGPG' and version == 1
    assets = {}
    pos = 8
    for _ in range(count):
        length, = struct.unpack_from('<H', data, pos)
        pos += 2
        name = data[pos:pos+length].decode()
        pos += length
        offset, size = struct.unpack_from('<II', data, pos)
        pos += 8
        assets[name] = data[offset:offset+size]
    return catalogs, assets


def fit(image, width, height):
    ratio = min(width / image.width, height / image.height)
    return image.resize((round(image.width * ratio), round(image.height * ratio)), RESAMPLE)


def ramp(stops, u):
    u = min(1., max(0., u))
    for (a, first), (b, last) in zip(stops, stops[1:]):
        if u <= b:
            return tuple(round(x + (y-x) * (u-a)/(b-a)) for x, y in zip(first, last))
    return stops[-1][1]


def tile(glyph, shape, role, dark):
    # ProgramIconStack adds two points of bleed outside its 22pt frame.
    # drawTile receives the full image side, including those two points.
    n = PIXELS
    s = n / 22
    def rect(inset):
        x, y = (.5+inset)*s, (2.5+inset)*s
        return (round(x), round(y), n-round(x)-1, n-round(y)-1)
    out = Image.new('RGBA', (n, n))
    draw = ImageDraw.Draw(out)
    # Core Graphics centers strokes, Pillow draws them inside the path.
    draw.rounded_rectangle(rect(-.325), 5.325*s, '#1a1e21' if dark else 'white',
                           '#090909' if dark else '#c7c8cb', round(.65*s))
    shade = Image.new('RGBA', (n,n))
    ImageDraw.Draw(shade).rounded_rectangle(rect(0), 5*s, (0,0,0,90 if dark else 36))
    shade = shade.filter(ImageFilter.GaussianBlur(.8*s))
    under = Image.new('RGBA', (n,n))
    under.alpha_composite(shade, (0,round(.4*s)))
    under.alpha_composite(out)
    face = Image.new('RGBA', (n,n))
    mask = Image.new('L', (n,n))
    inset = .6 if dark else .9
    box = rect(inset)
    ImageDraw.Draw(mask).rounded_rectangle(box, 4*s, 255)
    steps = [(p, ImageColor.getrgb(role[k])) for p,k in ((0,'top'),(.45,'middle'),(1,'bottom'))]
    pen = ImageDraw.Draw(face)
    for y in range(n):
        u = (y-box[1])/(box[3]-box[1])
        shine = max(0., 1.-2*u)*(.1 if dark else .2)
        pen.line((0,y,n,y), tuple(round(c+(255-c)*shine) for c in ramp(steps,u)))
    under.paste(face,(0,0),mask)
    edge = Image.new('RGBA', (n,n))
    ImageDraw.Draw(edge).rounded_rectangle(rect(inset-.3),4.3*s,outline=(255,255,255,51 if dark else 191),width=round(.6*s))
    under.alpha_composite(edge)
    ink = fit(shape,n/2,n*10/24)
    if glyph['tileRendering']=='template':
        alpha = ink.getchannel('A')
        ink = Image.new('RGBA',ink.size,role['foreground'])
        for layer in glyph.get('foregroundGradient',[]):
            assert layer['angle'] in (0,90)
            stops = [(p, ImageColor.getrgb(c)) for p,c in layer['stops']]
            overlay = Image.new('RGBA',ink.size)
            pen = ImageDraw.Draw(overlay)
            if layer['angle']==90:
                for y in range(ink.height):
                    pen.line((0,y,ink.width,y),ramp(stops,1.-y/(ink.height-1)))
            else:
                for x in range(ink.width):
                    pen.line((x,0,x,ink.height),ramp(stops,x/(ink.width-1)))
            ink.alpha_composite(overlay)
        ink.putalpha(alpha)
    under.alpha_composite(ink, ((n-ink.width)//2,(n-ink.height)//2))
    return under


def main():
    # Node and Python are HEIC payloads despite their catalog extensions.
    register_heif_opener()
    catalogs, assets = unpack()
    glyphs = [g for c in catalogs for g in c['glyphs']]
    roles = {k:v for c in catalogs for k,v in c['tileRoles'].items()}
    atlas = Image.new('RGBA',(5*SIDE,len(glyphs)*SIDE))
    for i,g in enumerate(glyphs):
        data = assets[g['file']]
        if data.startswith(b'%PDF'):
            with pypdfium2.PdfDocument(data) as doc:
                page = doc[0]
                raw = page.render(scale=192/max(page.get_size()),fill_color=(0,0,0,0)).to_pil().convert('RGBA')
        else:
            raw = Image.open(BytesIO(data)).convert('RGBA')
        for dark in (False,True):
            normal = tile(g,raw,roles[g['tileRole']],dark)
            for tilt in (False,True):
                img = normal.rotate(5,Image.Resampling.BICUBIC) if tilt else normal
                atlas.paste(img.resize((SIDE,SIDE),RESAMPLE),((2*dark+tilt)*SIDE,i*SIDE))
        header = fit(raw,SIDE,SIDE)
        alpha = header.getchannel('A')
        if g['headerRendering']=='luminance':
            alpha = ImageChops.multiply(alpha,header.convert('L'))
        header = Image.new('RGBA',header.size,'white')
        header.putalpha(alpha)
        atlas.paste(header,(4*SIDE+(SIDE-header.width)//2,i*SIDE+(SIDE-header.height)//2))
    atlas.save(ROOT/'assets/programs.png',optimize=True)
    print('Generated',len(glyphs),'programs')


if __name__=='__main__':
    main()
