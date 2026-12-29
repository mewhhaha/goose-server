"""Compile the documented samples as a separate project, outside the source tree."""

import os
from pathlib import Path
import re
import subprocess
from tempfile import TemporaryDirectory

from integration import BUILD, program


ROOT = Path(__file__).resolve().parents[1]


def examples(path):
    return re.findall(r"^```goose\n(.*?)^```$", (ROOT / path).read_text(), re.M | re.S)


def main():
    demo, = examples("README.md")
    standalone = {}
    for guide in ("lockstep", "navigation", "fps", "replication"):
        sample, = examples(f"docs/{guide}.md")
        standalone[f"demo_{guide}.goose"] = sample
    listen, grants, rewind, interpolate = examples("docs/api.md")
    position, body = rewind.split("\n", 1)
    # The guide presents fragments inside a game. Bind their surrounding
    # variables in an application with a sibling module and a nested import.
    sources = {
        "server.goose": demo,
        **standalone,
        "level.txt": "waterfall",
        "state/types.goose": position,
        "state.goose": "import state.types;\n",
        "sample.goose": f"""
import server;
import server.client;
import server.tickets;
import state;
let level = embed_file("level.txt");
fn main() {{
    assert(level == "waterfall");
    {listen}
    {grants}
    assert(issued && tickets::redeem(book, ticket[..]) == 42);
    var c = client::Client {{}};
    let shooter: u32 = 42;
    {body}
    {interpolate}
}}
""",
    }
    with TemporaryDirectory(prefix="sample game ", dir=BUILD.resolve()) as directory:
        folder = Path(directory) / "src"
        out = Path(directory) / "out"
        (folder / "state").mkdir(parents=True)
        out.mkdir()
        if (BUILD / "tools").is_dir():
            (out / "tools").symlink_to(BUILD.resolve() / "tools", target_is_directory=True)
        for path, data in sources.items():
            (folder / path).write_text(data)
        subprocess.run(
            [ROOT / "build.sh", folder / "server.goose", folder / "sample.goose",
             *(folder / filename for filename in standalone)],
            check=True, env=dict(os.environ, BUILD_DIR=str(out)),
        )
        after = {str(f.relative_to(folder)): f.read_text() for f in folder.rglob("*") if f.is_file()}
        if after != sources:
            raise AssertionError("building the examples changed the game source tree")
        for filename in standalone:
            subprocess.run(program(out / Path(filename).stem), check=True, timeout=5,
                           stdout=subprocess.DEVNULL)
        result = subprocess.check_output(program(out / "sample"), text=True, timeout=5)
        if not result.startswith("port "):
            raise AssertionError(result)
    print("documentation samples passed")


if __name__ == "__main__":
    main()
