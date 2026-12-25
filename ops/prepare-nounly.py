"""Build a private Sites page from the authorized Nounly v3 dist directory.

python3 ops/prepare-nounly.py /private/checkout/dist /private/nounly.html
Keep output outside Git and Pages. Use the existing private site nounly-practice-v3
(root page, title Nounly), shared only with the intended Muffly accounts.
"""
import base64
import hashlib
import json
from pathlib import Path
import re
import sys


def package(root):
    def read(name):
        return (root / name).read_text(encoding="utf-8")

    def asset(name, mime):
        return "data:" + mime + ";base64," + base64.b64encode((root / name).read_bytes()).decode()

    source = read("questions.js")
    questions = json.loads(source.split("const questions = ", 1)[1].strip().removesuffix(";"))
    if len(questions) != 160 or sum(row[0].split("*")[1] == row[1] for row in questions) != 80:
        raise ValueError("Expected the advanced deck")

    css = re.sub(r'url\(\./(fonts/\w+\.ttf)\)', lambda m: 'url(' + asset(m[1], 'font/ttf') + ')', read("style.css"))
    licenses = "\n".join(read(f"fonts/{font}-license.txt") for font in ("dm-sans", "lora"))
    html = re.sub(r'  <(?:link|script) .*\n', '', read("index.html"))
    policy = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; font-src data:; base-uri 'none'; form-action 'none'"
    html = html.replace("<head>", f'<head><meta http-equiv="Content-Security-Policy" content="{policy}">')
    html = html.replace("</head>", f"<style>/*{licenses}*/\n{css}</style></head>")

    # No legacy progress, cookies or direct storage access inside the sandbox.
    app = read("app.js")
    app = app[:app.index("// The previous deck")] + app[app.index("const responseLabel="):]
    app = app.replace("priorResults()", "null").replace("localStorage.getItem(key)", "initial")
    app = app.replace("localStorage.setItem(key,JSON.stringify(state))",
                      "parent.postMessage({nounly:JSON.stringify(state)},'*')")
    app = app.replace("saved in this browser", "saved for this account on this device")
    # WebModule deliberately blocks blob navigation. Show the original selectable
    # JSON export directly on iPhone without expanding the native message bridge.
    app = app.replace("anchor.click();", "if (!native) anchor.click();")
    app = app.replace("Your JSON download includes", "Your JSON report includes")
    app = app.replace("$('rawReport').value=json;", """$('rawReport').value=json;
      if (native) {
        dialog.querySelector('.fallback').open=true;
        dialog.querySelector('[data-action="export"]').remove();
      }""")
    if "localStorage" in app or "</script" in app + source:
        raise ValueError("Unexpected script")
    script = """
    window.addEventListener('message', function start(event) {
      if (event.source !== parent || !event.data?.openNounly) return;
      window.removeEventListener('message',start);
      const initial = event.data.progress;
      const native = event.data.native;
      window.addEventListener('message', e => {
        if (e.source === parent && e.data?.storageFailed) document.getElementById('storage').hidden = false;
      });
    """ + source + "\n" + app + "\n});"
    html = html.replace("</body>", "<script>" + script + "</script></body>")
    for image in ("icon.svg", "book.svg"):
        html = html.replace("./" + image, asset(image, "image/svg+xml"))
    if "url(./" in html or 'src="./' in html:
        raise ValueError("Unbundled asset")
    return html.encode()


if __name__ == "__main__":
    root, destination = map(Path, sys.argv[1:])
    data = package(root)
    with destination.open("xb") as output:
        destination.chmod(0o600)
        output.write(data)
    print(hashlib.sha256(data).hexdigest())
