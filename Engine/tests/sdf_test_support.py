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


def mesh_faults(vertices, triangles):
    """What other software rejects in an indexed triangle mesh, counted
    independently of the kernel:
    - coincident: vertices at the position of an earlier vertex,
    - unused: vertices of no triangle,
    - flat: triangles without area,
    - unpaired: edges that do not join exactly two triangles running along
      them in opposite directions,
    - pinched: vertices whose triangles do not form one fan,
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
    return {"coincident": count - len(np.unique(vertices, axis=0)), "unused": int(np.sum(~used)),
            "flat": int(np.sum(np.linalg.norm(normals, axis=1) == 0)), "unpaired": unpaired, "pinched": pinched,
            "volumes": sorted(volumes.tolist(), key=abs, reverse=True)}
