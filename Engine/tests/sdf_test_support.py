"""Shared helpers for Engine tests: builds through the worker, staged native
operations on a build's artifact, and 3MF readback."""
import itertools
import json
from pathlib import Path
import shutil
import sys
import tempfile
import xml.etree.ElementTree as ET
import zipfile

import numpy as np

ENGINE = Path(__file__).resolve().parents[1]
ROOT = ENGINE.parent
if str(ENGINE) not in sys.path:
    sys.path.insert(0, str(ENGINE))

import worker  # noqa: E402

_counter = itertools.count()


def script_spec(script, title="Python design", **extra):
    return {"title": title, "summary": "SDF geometry test", "units": "mm", "script": script, **extra}


def temporary_folder(test):
    folder = Path(tempfile.mkdtemp())
    test.addCleanup(shutil.rmtree, folder, True)
    return folder


def build(test, script, threads=2, **extra):
    """(result, output folder) of a worker build of `script`."""
    folder = temporary_folder(test) / "build"
    folder.mkdir()
    (folder / "request.json").write_text(json.dumps(script_spec(script, **extra)))
    return worker.run(folder / "request.json", folder, threads), folder


def native(build_folder, result, operation, threads=2, serving=False, **fields):
    """(report, folder) of a native operation on a build's staged artifact."""
    folder = build_folder.parent / f"{operation}-{next(_counter)}"
    folder.mkdir()
    shutil.copyfile(build_folder / "model.rsdf", folder / "source.rsdf")
    request = {"operation": operation, "artifact": "source.rsdf",
               "artifactIdentity": str(build_folder / "model.rsdf"), "partRoots": result["partRoots"], **fields}
    (folder / "request.json").write_text(json.dumps(request))
    report = worker.run(folder / "request.json", folder, threads, native_only=serving)
    assert json.loads((folder / "result.json").read_text()) == json.loads(json.dumps(report))
    return report, folder


def read_3mf(path):
    """Triangle corners and ordered (name, sRGB hex color, vertices, triangles) objects."""
    namespaces = {"": "http://schemas.microsoft.com/3dmanufacturing/core/2015/02",
                  "m": "http://schemas.microsoft.com/3dmanufacturing/material/2015/02"}
    with zipfile.ZipFile(path) as package:
        relations = ET.fromstring(package.read("_rels/.rels"))
        model_path, = [relation.attrib["Target"].lstrip("/") for relation in relations
                       if relation.attrib["Type"] == "http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel"]
        types = ET.fromstring(package.read("[Content_Types].xml"))
        assert any(entry.get("Extension") == "model" or entry.get("PartName") == "/" + model_path for entry in types
                   if entry.get("ContentType") == "application/vnd.ms-package.3dmanufacturing-3dmodel+xml")
        model = ET.fromstring(package.read(model_path))
    assert model.attrib["unit"] == "millimeter"
    colors = {group.attrib["id"]: [entry.attrib["color"] for entry in group.findall("m:color", namespaces)]
              for group in model.findall("resources/m:colorgroup", namespaces)}
    objects = {obj.attrib["id"]: obj for obj in model.findall("resources/object", namespaces)}
    items = []
    for item in model.findall("build/item", namespaces):
        assert item.get("transform") is None  # Pose is baked into exported coordinates.
        obj = objects[item.attrib["objectid"]]
        color = colors[obj.attrib["pid"]][int(obj.attrib["pindex"])]
        vertices = np.array([[float(vertex.attrib[axis]) for axis in ("x", "y", "z")]
                             for vertex in obj.findall("mesh/vertices/vertex", namespaces)], dtype=np.float64)
        triangles = np.array([[int(triangle.attrib[index]) for index in ("v1", "v2", "v3")]
                              for triangle in obj.findall("mesh/triangles/triangle", namespaces)], dtype=np.int64)
        assert np.isfinite(vertices).all() and 0 <= triangles.min() and triangles.max() < len(vertices)
        items.append((obj.attrib["name"], color, vertices, triangles))
    return np.concatenate([vertices[triangles] for _, _, vertices, triangles in items]), items


def signed_volume(corners):
    a, b, c = corners[:, 0], corners[:, 1], corners[:, 2]
    return float(np.einsum("ij,ij->i", a, np.cross(b, c)).sum() / 6)


def edge_uses(triangles):
    """Directed edges (3N, 2) of triangles given as vertex index rows."""
    triangles = np.asarray(triangles).reshape(-1, 3)
    directed = np.concatenate([triangles[:, [0, 1]], triangles[:, [1, 2]], triangles[:, [2, 0]]])
    return directed


def assert_closed_and_outward(test, positions, triangles):
    """Every edge joins exactly two triangles with opposite directions
    (watertight, consistently oriented), and the enclosed volume is positive.
    Vertices split for crease shading are welded by their identical positions."""
    positions = np.asarray(positions, dtype=np.float32).reshape(-1, 3)
    _, weld = np.unique(positions, axis=0, return_inverse=True)
    triangles = weld.reshape(-1)[np.asarray(triangles, dtype=np.int64).reshape(-1, 3)]
    directed = edge_uses(triangles)
    unique_directed, counts = np.unique(directed, axis=0, return_counts=True)
    test.assertTrue((counts == 1).all(), "Each directed edge appears once (consistent winding).")
    reverse = {tuple(edge) for edge in unique_directed.tolist()}
    test.assertTrue(all((b, a) in reverse for a, b in unique_directed.tolist()), "Every edge has a twin.")
    welded = np.zeros((int(weld.max()) + 1, 3))
    welded[weld.reshape(-1)] = positions
    test.assertGreater(signed_volume(welded[triangles]), 0)


def _groups(count, pairs):
    """A group label per node for `count` nodes joined by `pairs` (N, 2)."""
    label = np.arange(count)
    pairs = np.asarray(pairs, dtype=np.int64).reshape(-1, 2)
    while len(pairs):
        a, b = label[pairs[:, 0]], label[pairs[:, 1]]
        low, high = np.minimum(a, b), np.maximum(a, b)
        if not (low != high).any():
            break
        np.minimum.at(label, high, low)
        while not np.array_equal(label[label], label):
            label = label[label]
    return label


def _sides(a, b, c, d):
    """The sign of the volume of each tetrahedron a, b, c, d (rows), 0 where
    rounding could change it."""
    u, v, w = b - a, c - a, d - a
    value = np.einsum("ij,ij->i", np.cross(u, v), w)
    scale = np.linalg.norm(u, axis=1) * np.linalg.norm(v, axis=1) * np.linalg.norm(w, axis=1)
    return np.where(np.abs(value) > 1e-11 * scale, np.sign(value), 0.0)


def _crossing_pairs(vertices, triangles, chunk=2_000_000):
    """How many pairs of triangles cross: an edge of one passes through the
    interior of the other. Triangles that share an edge are not tried, nor
    is an edge from a vertex they share."""
    corners = vertices[triangles]
    lo, hi = corners.min(axis=1), corners.max(axis=1)
    order = np.argsort(lo[:, 0], kind="stable")
    lo, hi = lo[order], hi[order]
    # Sweep along x: each triangle against the later ones that start before it ends.
    counts = np.searchsorted(lo[:, 0], hi[:, 0], side="right") - np.arange(len(order)) - 1
    total, start, crossing = np.cumsum(counts), 0, 0
    while start < len(order):
        stop = max(start + 1, int(np.searchsorted(total, (total[start - 1] if start else 0) + chunk, side="right")))
        rows = np.arange(start, min(stop, len(order)))
        start = stop
        first = np.repeat(rows, counts[rows])
        second = first + 1 + np.arange(len(first)) - np.repeat(np.cumsum(counts[rows]) - counts[rows], counts[rows])
        boxes = np.all((lo[second, 1:] <= hi[first, 1:]) & (lo[first, 1:] <= hi[second, 1:]), axis=1)
        first, second = order[first[boxes]], order[second[boxes]]
        apart = (triangles[first][:, :, None] == triangles[second][:, None, :]).sum(axis=(1, 2)) < 2
        first, second = first[apart], second[apart]
        proper = np.zeros(len(first), dtype=bool)
        for edges, faces in ((first, second), (second, first)):
            c0, c1, c2 = corners[faces, 0], corners[faces, 1], corners[faces, 2]
            for k in range(3):
                tail, head = triangles[edges, k], triangles[edges, (k + 1) % 3]
                free = ~((triangles[faces] == tail[:, None]) | (triangles[faces] == head[:, None])).any(axis=1)
                a, b = vertices[tail], vertices[head]
                rows = np.flatnonzero(free & (_sides(c0, c1, c2, a) * _sides(c0, c1, c2, b) < 0))
                if not len(rows):
                    continue
                around = [_sides(a[rows], b[rows], p[rows], q[rows]) for p, q in ((c0, c1), (c1, c2), (c2, c0))]
                proper[rows[(around[0] == around[1]) & (around[1] == around[2]) & (around[0] != 0)]] = True
        crossing += int(proper.sum())
    return crossing


def _close_pairs(vertices, reach):
    """How many pairs of vertices are closer than reach."""
    if not reach > 0 or len(vertices) < 2:
        return 0
    cells = np.floor(vertices / reach).astype(np.int64)
    cells -= cells.min(axis=0) - 1
    span = cells.max(axis=0) + 2
    key = (cells[:, 0] * span[1] + cells[:, 1]) * span[2] + cells[:, 2]
    order = np.argsort(key, kind="stable")
    ordered, count = key[order], 0
    # Each vertex against those of its own cell and of half of the cells around it.
    for offset in itertools.product((-1, 0, 1), repeat=3):
        if offset < (0, 0, 0):
            continue
        other = key + (offset[0] * span[1] + offset[1]) * span[2] + offset[2]
        low, high = np.searchsorted(ordered, other, side="left"), np.searchsorted(ordered, other, side="right")
        sizes = high - low
        rows = np.repeat(np.arange(len(vertices)), sizes)
        columns = order[np.arange(len(rows)) - np.repeat(np.cumsum(sizes) - sizes, sizes) + np.repeat(low, sizes)]
        near = np.linalg.norm(vertices[rows] - vertices[columns], axis=1) < reach
        count += int(np.sum(near & (rows < columns) if offset == (0, 0, 0) else near))
    return count


def mesh_faults(vertices, triangles, spacing=0.0):

    """What other software rejects in an indexed triangle mesh, counted
    independently of the kernel:
    - coincident: vertices at the position of an earlier vertex,
    - unused: vertices of no triangle,
    - flat: triangles without area,
    - unpaired: edges that do not join exactly two triangles running along
      them in opposite directions,
    - pinched: vertices whose triangles do not form one fan,
    - crossing: pairs of triangles where an edge of one passes through the
      other,
    - close: pairs of vertices closer than `spacing`, which a reader that
      shares vertices within a tolerance, or rounds them to a grid, joins,
    - low: triangles whose shortest altitude is below `spacing`,
    and `volumes`, the volume each connected shell encloses (negative when it
    faces inward), largest first."""
    vertices = np.asarray(vertices, dtype=np.float64).reshape(-1, 3)
    triangles = np.asarray(triangles, dtype=np.int64).reshape(-1, 3)
    count, size = len(vertices), len(triangles)
    corners = vertices[triangles]
    normals = np.cross(corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0])
    # Corner k of triangle t is node k * size + t; its edge runs to the next corner.
    tail, head = triangles.T.reshape(-1), triangles[:, [1, 2, 0]].T.reshape(-1)
    owner = np.tile(np.arange(size), 3)
    key = np.minimum(tail, head) * count + np.maximum(tail, head)
    order = np.argsort(key, kind="stable")
    _, start, uses = np.unique(key[order], return_index=True, return_counts=True)
    first, second = order[start[uses == 2]], order[start[uses == 2] + 1]
    opposite = tail[first] == head[second]
    unpaired = int(np.sum(uses != 2) + np.sum(~opposite))
    first, second = first[opposite], second[opposite]

    def node(triangle, vertex):
        return np.argmax(triangles[triangle] == vertex[:, None], axis=1) * size + triangle

    # Around a vertex, triangles join through the paired edges that end there.
    links = [np.stack([node(owner[first], end), node(owner[second], end)], axis=1) for end in (tail[first], head[first])]
    fans = _groups(3 * size, np.concatenate(links))
    pinched = int(np.sum(np.bincount(np.unique(np.stack([tail, fans], axis=1), axis=0)[:, 0], minlength=count) > 1))
    _, shell = np.unique(_groups(size, np.stack([owner[first], owner[second]], axis=1)), return_inverse=True)
    local = corners - (vertices.mean(axis=0) if count else 0)
    volumes = np.bincount(shell.reshape(-1), weights=np.einsum("ij,ij->i", local[:, 0], np.cross(local[:, 1], local[:, 2])) / 6)
    used = np.zeros(count, dtype=bool)
    used[triangles.reshape(-1)] = True
    longest = np.linalg.norm(corners - np.roll(corners, 1, axis=1), axis=2).max(axis=1)
    return {"coincident": count - len(np.unique(vertices, axis=0)), "unused": int(np.sum(~used)),
            "flat": int(np.sum(np.linalg.norm(normals, axis=1) == 0)), "unpaired": unpaired, "pinched": pinched,
            "crossing": _crossing_pairs(vertices, triangles), "close": _close_pairs(vertices, spacing),
            "low": int(np.sum(np.linalg.norm(normals, axis=1) < spacing * longest)),
            "volumes": sorted(volumes.tolist(), key=abs, reverse=True)}
