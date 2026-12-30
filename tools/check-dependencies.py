"""Check local dependency cycles, without importing or starting the application."""
import ast
import json
import re
from graphlib import CycleError, TopologicalSorter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MAIN = ROOT / 'entry/src/main'


def source(path):
    return path.read_text(encoding='utf-8-sig')


def check(label, graph, roots=()):
    missing = set(roots).union(*graph.values()).difference(graph)
    if missing:
        raise SystemExit(f'{label} unresolved local modules: {sorted(map(str, missing))}')
    try:
        tuple(TopologicalSorter(graph).static_order())
    except CycleError as exc:
        raise SystemExit(f'{label} cycle: ' + ' -> '.join(map(str, exc.args[1]))) from None
    print(f'{label}: {len(graph)} files, {sum(map(len, graph.values()))} edges, no cycles')
    if roots:
        seen, pending = set(), list(roots)
        while pending:
            item = pending.pop()
            if item not in seen:
                seen.add(item)
                pending.extend(graph[item])
        print(f'  reachable: {len(seen)}; outside static entry graph (review only): {len(graph) - len(seen)}')
        for item in sorted(graph.keys() - seen):
            print('  ', item)


def arkts():
    root = MAIN / 'ets'
    imports = re.compile(r"""(?:\bfrom\s*|\bimport\s*(?:\(\s*)?)['"](\.[^'"]+)['"]""")
    graph = {}
    for path in root.rglob('*.ets'):
        graph[path.relative_to(root)] = {
            (path.parent / name).resolve().with_suffix('.ets').relative_to(root)
            for name in imports.findall(source(path))}
    roots = {Path(entry).relative_to('ets') for entry in
             re.findall(r'"srcEntry"\s*:\s*"([^"]+\.ets)"', source(MAIN / 'module.json5'))}
    pages = json.loads(source(MAIN / 'resources/base/profile/main_pages.json'))
    roots.update(Path(page + '.ets') for page in pages['src'])
    check('ArkTS', graph, roots)


def python_bridge():
    root = ROOT / 'pc/hdcctl_pc'
    graph = {}
    for path in root.glob('*.py'):
        edges = set()
        for node in ast.walk(ast.parse(source(path))):
            if isinstance(node, ast.ImportFrom):
                if node.level:
                    edges.add(node.module or '__init__')
                elif node.module and node.module.startswith('hdcctl_pc.'):
                    edges.add(node.module.split('.')[1])
            elif isinstance(node, ast.Import):
                edges.update(a.name.split('.')[1] for a in node.names if a.name.startswith('hdcctl_pc.'))
        graph[path.stem] = edges
    check('PC Python', graph, {'__main__'})


def native():
    root = MAIN / 'cpp'
    files = {p.relative_to(root) for p in root.rglob('*')
             if p.suffix in {'.cpp', '.c', '.h', '.hpp'} and not {'vendor', 'tests'}.intersection(p.parts)}
    graph = {}
    for path in files:
        edges = set()
        for name in re.findall(r'^\s*#\s*include\s*"([^"]+)"', source(root / path), re.M):
            candidates = [(root / path.parent / name).resolve(), root / 'quickjs' / name, root / 'agent' / name]
            for candidate in candidates:
                if candidate.is_relative_to(root) and candidate.relative_to(root) in files:
                    edges.add(candidate.relative_to(root))
                    break
        graph[path] = edges
    check('Native local includes', graph)


if __name__ == '__main__':
    arkts()
    python_bridge()
    native()
