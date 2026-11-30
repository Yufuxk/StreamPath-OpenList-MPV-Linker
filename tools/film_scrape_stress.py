"""生成混合刮削压力清单和独立真值。"""
import argparse
import json
import random
from pathlib import Path


def generate(output, seed, containers):
    rng = random.Random(seed)
    works = {}
    entries = {}
    expected = {}
    names = ["远海", "青丘", "雪原", "晚风", "长夜", "晨星", "雾岛", "向北",
             "雨径", "光城", "赤沙", "云巢", "南岸", "山谷", "破晓", "白昼"]
    for kind, base in [("movie", 1000), ("tv", 2000)]:
        for i, name in enumerate(names):
            title = f"{name}{'远航' if kind == 'movie' else '纪事'}"
            works[(kind, i)] = {
                "kind": kind, "id": base + i, "title": title,
                "original": f"{['Silver', 'Blue', 'Winter', 'North'][i % 4]} "
                            f"{'Voyage' if kind == 'movie' else 'Chronicle'} {i + 1}",
                "year": 1999 + i,
            }

    def register(path, directory):
        parent, name = path.rsplit("/", 1)
        if parent != "Stress" and parent not in entries:
            register(parent, True)
        entries[path] = {"parent": parent, "name": name, "directory": directory}

    def media(path, work, season=None, episode=None, directory=False):
        register(path, directory)
        if directory:
            register(f"{path}/BDMV", True)
        expected[path] = {"type": work["kind"], "tmdbId": work["id"],
                          "season": season, "episode": episode}

    for index in range(containers):
        kind = "movie" if index % 2 == 0 else "tv"
        work = works[(kind, rng.randrange(len(names)))]
        title, year = work["title"], work["year"]
        category = (["Mix", "1. 片单", "收集・映像", "ライブラリ"][index % 4])
        depth = rng.randrange(7)
        levels = "/".join([f"卷 {index:05d}"] + [
            f"{i + 1}. 第{index % 9 + 1}组" for i in range(depth)
        ])
        label = [title, f"{title} ({year})", f"{year} -《{title}》"][index % 3]
        root = f"Stress/{category}/{levels}/{label}"
        if kind == "movie":
            for variant, suffix in enumerate([
                "BlueRay.REMUX.1080p.AVC.FLAC.mkv", "WEB-DL.2160p.HEVC.strm",
                "1080p.Directors.Cut.mkv", "720p.HDTV.mkv", "4K.iso",
            ]):
                selected = work["original"] if variant == 3 else title
                date = f".{year}" if (index + variant) % 3 else ""
                media(f"{root}/{selected}{date}.{suffix}", work)
            media(f"{root}/{title}.{year}.BlueRay", work, directory=True)
        else:
            season = 1 + index % 3
            directory = [f"Season {season}", f"S{season:02d}",
                         f"{season}.《{title} 第{season}季》"][index % 3]
            for episode in range(1, 7):
                chosen = [f"{title}.S{season:02d}E{episode:02d}.BlueRay.mkv",
                          f"{title}.S{season:02d}E{episode:02d}.{year}.2160p.strm",
                          f"{title}.{season}x{episode:02d}.720p.HDTV.mkv",
                          f"{title} 第{episode:02d}话.mkv",
                          f"{title} EP{episode:02d}.mkv",
                          f"[ANi] {title} - {episode:02d} [1080p].mkv"][episode - 1]
                media(f"{root}/{directory}/{chosen}", work, season, episode)

    for (kind, i), work in works.items():
        title = work["title"]
        if kind == "movie":
            media(f"Stress/{title}.mkv", work)
        else:
            media(f"Stress/{title}.S01E01.mkv", work, 1, 1)
            media(f"Stress/{title}.S00E01.mkv", work, 0, 1)

    manifest = {
        "roots": [{"type": "mixed", "path": "Stress"}],
        "entries": list(entries.values()),
        "fixtureTmdb": list(works.values()),
    }
    output.mkdir(parents=True, exist_ok=True)
    (output / "manifest.json").write_text(
        json.dumps(manifest, ensure_ascii=False), encoding="utf-8")
    (output / "expected.json").write_text(
        json.dumps(expected, ensure_ascii=False), encoding="utf-8")
    print(f"seed={seed} media={len(expected)} "
          f"directories={sum(entry['directory'] for entry in entries.values()) + 1}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("output", type=Path)
    parser.add_argument("--seed", type=int, required=True)
    parser.add_argument("--containers", type=int, default=5000)
    options = parser.parse_args()
    generate(options.output, options.seed, options.containers)
