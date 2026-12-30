"""Hosted fixture-only assembly. Ordinary runner user; root driver independently pins code."""
import hashlib,io,json,os,pathlib,stat,sys,tarfile,tempfile,shutil
P=pathlib.Path
HERE=P(__file__).resolve().parent
def digest(b):return hashlib.sha256(b).hexdigest()
def canonical(o):return json.dumps(o,sort_keys=True,separators=(',',':')).encode()
def assemble(src,node,out):
    assert os.geteuid()!=0 and not out.exists()
    pins=json.loads((HERE/'ci-inputs/source-pins.json').read_bytes())
    rpins=json.loads((HERE/'ci-inputs/runtime-pins.json').read_bytes())
    files={n:(HERE/'ci-inputs'/n).read_bytes() for n in pins}
    assert all(digest(b)==pins[n] for n,b in files.items())
    shape=HERE/'production-shape'
    shape_pins=json.loads((shape/'source-pins.json').read_bytes())
    extra={'production_shape.py':(shape/'production_shape.py').read_bytes(),
           'production-shape-pins.json':(shape/'source-pins.json').read_bytes()}
    extra.update({'prodshape_'+n:(shape/'source'/n).read_bytes() for n in shape_pins})
    assert all(digest(extra['prodshape_'+n])==pin for n,pin in shape_pins.items())
    assert not (files.keys() & extra.keys())
    files.update(extra)

    assert all(digest((src/n).read_bytes())==pin for n,pin in rpins.items())
    assert digest(node.read_bytes())=='ba7073582822078d8c90bca3facacc46690bc5366fab4b815aeef9148cd6e854'
    assert (src/'node_modules').is_dir()
    with tempfile.TemporaryDirectory() as temp:
        temp=P(temp); runtime=temp/'runtime';runtime.mkdir()
        (runtime/'app').mkdir();(runtime/'bin').mkdir()
        for n in rpins:shutil.copyfile(src/n,runtime/'app'/n)
        shutil.copytree(src/'node_modules',runtime/'app/node_modules',symlinks=True)
        # Copied dependency stores can be readonly; restore directory write
        # permission only in this disposable ordinary-user copy for cleanup.
        for dirpath, _, _ in os.walk(runtime, followlinks=False):
            q=P(dirpath);q.chmod(q.stat().st_mode|stat.S_IRWXU)

        (runtime/'app/.local').mkdir()
        shutil.copyfile(node,runtime/'bin/node')
        with tarfile.open(temp/'runtime.tar.gz','w:gz') as tar:
            for p in sorted(runtime.rglob('*')):
                rel=p.relative_to(runtime).as_posix();s=p.lstat();i=tarfile.TarInfo(rel)
                if stat.S_ISLNK(s.st_mode):
                    assert runtime.resolve() in p.resolve(strict=True).parents
                    i.type=tarfile.SYMTYPE;i.linkname=os.readlink(p);tar.addfile(i)
                elif stat.S_ISDIR(s.st_mode):i.type=tarfile.DIRTYPE;tar.addfile(i)
                else:
                    assert stat.S_ISREG(s.st_mode)
                    i.size=s.st_size
                    with p.open('rb') as f:tar.addfile(i,f)
        files['runtime.tar.gz']=(temp/'runtime.tar.gz').read_bytes()
    files['source-pins.json']=canonical({n:digest(b) for n,b in files.items()})
    with tarfile.open(out,'x') as tar:
        for n,b in sorted(files.items()):
            i=tarfile.TarInfo(n);i.size=len(b);tar.addfile(i,io.BytesIO(b))
    print(digest(out.read_bytes()))
if __name__=='__main__':assemble(*(P(x).resolve() for x in sys.argv[1:]))
