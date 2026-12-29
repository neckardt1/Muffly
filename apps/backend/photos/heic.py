"""Shared, full-resolution SDR export for the sandbox and the disposable renderer."""
import json
import os
import struct
import subprocess

# Both paths use the same encoder. libheif's x265 quality scale is independent
# of the JPEG and Apple HEIF scales. Keep x265 within the render slot's CPU budget.
QUALITY = 82
LIMIT = 50 * 1024**2


def complete_export(data):
    """Check the bounded, explicit-length HEIF boxes emitted by our renderer."""
    if not (256 <= len(data) <= LIMIT and data[4:12] in (b'ftypheix', b'ftypheic')):
        return False
    offset = 0
    media = metadata = False
    while offset < len(data):
        if len(data)-offset < 8:
            return False
        size,kind = struct.unpack_from('>I4s',data,offset)
        if not 8 <= size <= len(data)-offset:
            return False
        if kind == b'meta':
            # HEVCDecoderConfigurationRecord stores bitDepth{Luma,Chroma}Minus8
            # in the low three bits of bytes 17 and 18.
            meta = data[offset+8:offset+size]
            config = meta.find(b'hvcC') + 4
            metadata = (config >= 4 and config+19 <= len(meta) and meta[config] == 1
                        and meta[config+17] & 7 == meta[config+18] & 7 == 2
                        and (b'colrprof' in meta or b'colrrICC' in meta))
        if kind == b'mdat':
            media = size > 8
        offset += size
    return media and metadata


def render_heic(folder, source, target, sandbox, gpu=False):
    def run(args, timeout):
        return subprocess.run(sandbox + args, cwd=folder, check=True, capture_output=True,
                              timeout=timeout, env=dict(os.environ, OMP_NUM_THREADS='2',
                              OMP_THREAD_LIMIT='2', OPENBLAS_NUM_THREADS='1'))

    acceleration = ['--conf','opencl=true','--conf','opencl_device_priority=*/*/*/*/*','-d','perf'] if gpu else ['--disable-opencl']
    # A fresh darktable process renders upright pixels at its full output size.
    # Never feed a proof or an eight-bit intermediate to the HEVC encoder.
    png = folder/'export.png'
    try:
        result = run(['darktable-cli',source,'edit.xmp',png.name,'--icc-type','sRGB','--core',
                      '--library',':memory:','--conf','plugins/imageio/format/png/bpp=16',
                      '--conf','plugins/imageio/format/png/compression=1',*acceleration], 180)
        if gpu and not any(b'processed' in line and b'on GPU' in line
                           for line in (result.stdout+result.stderr).splitlines()):
            raise RuntimeError('OpenCL inactive')
        with png.open('rb') as f:
            header = f.read(26)
        if header[:8]!=b'\x89PNG\r\n\x1a\n' or header[24:26]!=b'\x10\x02':
            raise ValueError('Expected a 16-bit RGB render')
        width,height = struct.unpack('>II',header[16:24])
        run(['heif-enc','-e','x265','-q',str(QUALITY),'-b','10','-C','average',
             '-p','chroma=420','-p','preset=fast','-p','x265:pools=2','-p','x265:frame-threads=1',
             '-o',target.name,png.name], 150)
    finally:
        png.unlink(missing_ok=True)

    # Copy capture facts only. A source orientation, thumbnail, old profile or
    # RAW-specific metadata must not override the developed image.
    run(['exiftool','-overwrite_original','-TagsFromFile',source,'-EXIF:DateTimeOriginal',
         '-EXIF:OffsetTimeOriginal','-EXIF:SubSecTimeOriginal','-EXIF:CreateDate','-EXIF:Make',
         '-EXIF:Model','-EXIF:LensModel','-EXIF:ExposureTime','-EXIF:FNumber','-EXIF:ISO',
         '-EXIF:FocalLength','-GPS:all','-Orientation#=1',target.name], 30)
    info, = json.loads(run(['exiftool','-j','-n','-ImageWidth','-ImageHeight','-BitDepthLuma',
                            '-BitDepthChroma','-ProfileDescription','-Orientation','-MajorBrand',
                            '-MediaDataOffset','-MediaDataSize',target.name], 30).stdout)
    size = target.stat().st_size
    if not (info['MajorBrand'] in ('heix','heic') and info['BitDepthLuma']==info['BitDepthChroma']==10
            and info['ImageWidth']==width and info['ImageHeight']==height and min(width,height)>0
            and info['ProfileDescription'].startswith('sRGB') and info['Orientation']==1
            and 0 < info['MediaDataSize'] < size <= LIMIT
            and info['MediaDataOffset']+info['MediaDataSize']<=size
            and complete_export(target.read_bytes())):
        raise ValueError('Invalid 10-bit HEIC export')
