"""3MF exports are solids other software reads the way RAD made them.

Other software shares a mesh's vertices by position, takes every connected
shell for a body, and often merges a file's objects into one mesh first. A
third-party checker counted 2,772 "noise shells" and 2,219 "inverted normals"
in a 29-part figure whose every object the kernel had meshed closed and
manifold by its indices. The fixtures reproduce what it met, small:
- MASKS: parts cut from one body by masks that share boundaries. Meshed on
  one grid, parts that touch get identical vertices where they meet, and the
  merged file falls apart into shells along edges of four triangles.
- FEATHER: a part that thins to a feather edge, where the field forms
  pockets thinner than the tolerance (specks), dual contouring leaves
  triangles facing into the solid, and sheets that touch were kept apart only
  by copies of a vertex at one position, which sharing by position rejoins.
- BRICKS: parts that share sharp corners, where each has a vertex exactly.
Native tests are skipped without the kernel.
"""
import json
from pathlib import Path
import shutil
import tempfile
import unittest
from unittest import mock

import numpy as np

from sdf_test_support import mesh_faults, native, read_3mf, script_spec
import radsdf
from radsdf import SDFError, sphere, union
import sdf_ops
import worker

MASKS = """
body = union(ellipsoid((10, 8, 12)), ellipsoid((6, 6, 6), (0, -6, 9)), smooth=3)
eye = ellipsoid((2.2, 2.6, 2.1), (3.5, -9.5, 11))
socket = union(eye, ellipsoid((2.8, 3.2, 2.6), (3.5, -8.2, 11)).cut(normal=(0, 1, 0), point=(0, -9, 0), keep="above"),
               smooth=0.3)
mane = ellipsoid((9, 7, 9), (0, 4, 8)) - socket.offset(1.3)
result = [difference(body, mane, socket), body & mane, body & socket]
"""
FEATHER = """
ball = sphere(10)
cut = sphere(12, center=(0, 0, 3))
result = [ball - cut, ball & cut]
"""
BRICKS = """
result = [box((10, 10, 10)), box((10, 10, 10), center=(10, 0, 0)), box((20, 10, 10), center=(5, 10, 0))]
"""
CELL = 0.25
CLEAN = {"coincident": 0, "unused": 0, "flat": 0, "unpaired": 0, "pinched": 0}


def kernel_available():
    try:
        radsdf.kernel_version()
        return True
    except SDFError:
        return False


_BUILDS = {}


def built(script):
    """(result, output folder) of the module's one worker build of a fixture."""
    if script not in _BUILDS:
        folder = Path(tempfile.mkdtemp())
        unittest.addModuleCleanup(shutil.rmtree, folder, True)
        output = folder / "build"
        output.mkdir()
        (output / "request.json").write_text(json.dumps(script_spec(script)))
        _BUILDS[script] = (worker.run(output / "request.json", output, 2), output)
    return _BUILDS[script]


def shapes(script):
    """The parts of a fixture, for field queries."""
    names = {}
    exec("from radsdf import *\n" + script, names)
    return names["result"]


def shared(mesh):
    """A kernel mesh as other software reads it: (points, triangles) with
    vertices at one position shared."""
    points, index = np.unique(mesh.positions, axis=0, return_inverse=True)
    return points.astype(np.float64), index.reshape(-1)[mesh.triangles].astype(np.int64)


def faults(vertices, triangles):
    report = mesh_faults(vertices, triangles)
    return {key: report[key] for key in CLEAN}, report["volumes"]


def facing_inward(shape, vertices, triangles):
    """Triangles whose normal opposes the field's at their centroid."""
    corners = vertices[triangles]
    normals = np.cross(corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0])
    return int(np.sum(np.einsum("ij,ij->i", normals, shape.gradient(corners.mean(axis=1))) < 0))


def merged(objects):
    """(points, triangles, positions shared by objects) of a file's objects
    as one mesh with vertices shared by position."""
    vertices = np.concatenate([vertices for _, _, vertices, _ in objects])
    offsets = np.cumsum([0] + [len(vertices) for _, _, vertices, _ in objects])
    triangles = np.concatenate([triangles + offset for (_, _, _, triangles), offset in zip(objects, offsets)])
    points, index = np.unique(vertices, axis=0, return_inverse=True)
    return points, index.reshape(-1)[triangles], len(vertices) - len(points)


def plainly(test):
    """Exports as they were: every object on one grid, as extracted, written
    where it was meshed."""
    original = sdf_ops.Source.native_mesh

    def plain(self, solid, cell, threads, **options):
        return original(self, solid, cell, threads, **{**options, "lattice": 0, "solid_finish": False})

    for patch in (mock.patch.object(sdf_ops.Source, "native_mesh", plain),
                  mock.patch.object(sdf_ops, "separate_objects", lambda objects: None)):
        patch.start()
        test.addCleanup(patch.stop)


class SeparateObjectsTests(unittest.TestCase):
    def test_a_vertex_steps_off_each_position_an_earlier_object_holds(self):
        first = np.array([[1, 2, 3], [0, 0, 0], [5, 5, 5]], dtype=np.float32)
        second = np.array([[5, 5, 5], [-0.0, 0, 0], [7, 7, 7]], dtype=np.float32)
        third = np.array([[-64, 9, 9], [5, 5, 5]], dtype=np.float32)
        objects = [first.copy(), second.copy(), third.copy()]
        sdf_ops.separate_objects(objects)
        step = np.spacing(np.float32(64))  # of the largest coordinate
        self.assertEqual(objects[0].tobytes(), first.tobytes())
        self.assertEqual(objects[1].tolist(), [[5 + step, 5, 5], [step, 0, 0], [7, 7, 7]])
        self.assertEqual(objects[2].tolist(), [[-64, 9, 9], [5 + 2 * step, 5, 5]])
        self.assertEqual({points.dtype for points in objects}, {np.dtype(np.float32)})

    def test_objects_apart_and_single_objects_stay_as_they_are(self):
        for objects in ([np.array([[1, 2, 3], [4, 5, 6]], dtype=np.float32)],
                        [np.array([[1, 2, 3]], dtype=np.float32), np.array([[1, 2, 4]], dtype=np.float32)],
                        [np.zeros((0, 3), np.float32), np.zeros((0, 3), np.float32)]):
            before = [points.copy() for points in objects]
            sdf_ops.separate_objects(objects)
            self.assertEqual([points.tolist() for points in objects], [points.tolist() for points in before])
        origin = [np.zeros((1, 3), np.float32), np.zeros((1, 3), np.float32)]
        sdf_ops.separate_objects(origin)
        self.assertEqual(origin[0].tolist(), [[0, 0, 0]])
        self.assertGreater(origin[1][0, 0], 0)


@unittest.skipUnless(kernel_available(), "the native SDF kernel is not built")
class SolidMeshTests(unittest.TestCase):
    """Graph.native_mesh(solid=, lattice=)."""

    def mesh(self, shape, simplify=None, cell=CELL, **options):
        graph = radsdf.Graph(shape)
        self.addCleanup(graph.close)
        return graph.native_mesh(graph.roots[0], cell_size=cell, threads=2, tolerance=0.02, **options).mesh(simplify)

    def test_a_feather_edge_meshes_as_one_shell_of_distinct_vertices(self):
        part = shapes(FEATHER)[0]
        found, volumes = faults(*shared(self.mesh(part)))
        self.assertGreater(len(volumes), 100, "The fixture meshes with specks.")
        self.assertGreater(found["unpaired"], 100, "Sharing by position rejoins the fixture's separated sheets.")
        self.assertGreater(facing_inward(part, *shared(self.mesh(part))), 200)
        for simplify in (None, 0.01):
            with self.subTest(simplify=simplify):
                mesh = self.mesh(part, simplify, solid=True)
                self.assertEqual((mesh.stats["boundary_edges"], mesh.stats["nonmanifold_edges"]), (0, 0))
                self.assertEqual(mesh.stats["components"], 1)
                vertices, triangles = shared(mesh)
                found, volumes = faults(vertices, triangles)
                self.assertEqual(found, CLEAN)
                self.assertEqual(len(volumes), 1)
                # The specks held no volume to speak of.
                self.assertAlmostEqual(volumes[0] / self.mesh(part).stats["volume"], 1, delta=1e-3)
                self.assertLess(facing_inward(part, vertices, triangles), 0.01 * len(triangles))

    def test_solid_meshes_drop_only_shells_thinner_than_the_tolerance(self):
        # A ball 0.6 mm across beside the feathered part is a piece, not a speck.
        part = union(shapes(FEATHER)[0], sphere(0.3, center=(0, 0, -11)))
        _, volumes = faults(*shared(self.mesh(part, solid=True)))
        self.assertEqual(len(volumes), 2)
        self.assertAlmostEqual(volumes[1] / (4 / 3 * np.pi * 0.3 ** 3), 1, delta=0.2)
        # Alone, however thin, a shell is the part.
        alone = self.mesh(sphere(0.012), cell=0.004, solid=True)
        self.assertEqual(alone.stats["components"], 1)
        self.assertAlmostEqual(alone.stats["volume"] / (4 / 3 * np.pi * 0.012 ** 3), 1, delta=0.1)

    def test_solid_meshes_are_the_same_for_any_thread_count(self):
        part = shapes(FEATHER)[0]
        graph = radsdf.Graph(part)
        self.addCleanup(graph.close)
        meshes = [graph.native_mesh(graph.roots[0], cell_size=CELL, threads=threads, tolerance=0.02, solid=True).mesh(0.01)
                  for threads in (1, 4)]
        self.assertEqual(meshes[0].positions.tobytes(), meshes[1].positions.tobytes())
        self.assertEqual(meshes[0].triangles.tobytes(), meshes[1].triangles.tobytes())

    def test_meshes_on_different_lattices_share_no_vertices_where_their_surfaces_coincide(self):
        outside, inside = shapes(FEATHER)

        def positions(shape, **options):
            return {tuple(point) for point in self.mesh(shape, **options).positions.tolist()}

        first = positions(outside)
        self.assertEqual(first, positions(outside, lattice=0), "Lattice 0 is the grid meshes always had.")
        self.assertGreater(len(first & positions(inside)), 1000, "On one grid the cut's two sides are one mesh.")
        self.assertEqual(len(first & positions(inside, lattice=1)), 0)
        other = self.mesh(inside, lattice=1)
        self.assertAlmostEqual(other.stats["volume"] / self.mesh(inside).stats["volume"], 1, delta=1e-4)
        self.assertEqual(other.stats["components"], 1)


@unittest.skipUnless(kernel_available(), "the native SDF kernel is not built")
class ExportSolidsTests(unittest.TestCase):
    def export(self, script, **fields):
        result, output = built(script)
        report, folder = native(output, result, "export", cellSize=CELL, **fields)
        if "partFiles" in report:
            return [read_3mf(folder / record["path"])[1] for record in report["partFiles"]]
        return read_3mf(folder / "model.3mf")[1]

    def test_every_object_is_one_clean_shell(self):
        # Simplified, and (the harder fixture) with every triangle kept.
        for label, script, fields in (("masks", MASKS, {}), ("feather", FEATHER, {}), ("feather", FEATHER, {"tolerance": 0})):
            for name, _, vertices, triangles in self.export(script, **fields):
                with self.subTest(fixture=label, part=name, **fields):
                    found, volumes = faults(vertices, triangles)
                    self.assertEqual(found, CLEAN)
                    self.assertEqual(len(volumes), 1)
                    self.assertGreater(volumes[0], 0)

    def test_parts_that_touch_share_no_vertices_so_a_merged_file_keeps_its_shells(self):
        points, triangles, coincident = merged(self.export(MASKS))
        found, volumes = faults(points, triangles)
        self.assertEqual((coincident, found, len(volumes)), (0, CLEAN, 3))

    def test_parts_that_share_sharp_corners_share_no_vertices_either(self):
        objects = self.export(BRICKS)
        points, triangles, coincident = merged(objects)
        found, volumes = faults(points, triangles)
        self.assertEqual((coincident, found, len(volumes)), (0, CLEAN, 3))
        for (_, _, vertices, _), size in zip(objects, ((10, 10, 10), (10, 10, 10), (20, 10, 10))):
            self.assertEqual(len(vertices), 8)
            # A corner moved by at most two single-precision steps of the largest coordinate.
            extent = vertices.max(axis=0) - vertices.min(axis=0)
            self.assertLessEqual(float(np.abs(extent - size).max()), 2 * float(np.spacing(np.float32(15))))
        with mock.patch.object(sdf_ops, "separate_objects", lambda objects: None):
            points, triangles, coincident = merged(self.export(BRICKS))
        self.assertGreaterEqual(coincident, 6, "The bricks share corners where they were meshed.")
        self.assertGreater(faults(points, triangles)[0]["unpaired"], 0)

    def test_no_exported_triangle_faces_into_its_part(self):
        for shape, (_, _, vertices, triangles) in zip(shapes(MASKS), self.export(MASKS)):
            self.assertEqual(facing_inward(shape, vertices, triangles), 0)

    def test_a_part_alone_in_a_file_is_meshed_the_same_whatever_else_is_exported(self):
        files = self.export(MASKS, individualParts=[[2], [0, 1]])
        (_, _, alone, _), = files[0]
        (_, _, selected, _), = self.export(MASKS, solidIndices=[2])
        self.assertEqual(alone.tobytes(), selected.tobytes())
        # Two parts in one file are on different grids.
        points, triangles, coincident = merged(files[1])
        self.assertEqual((coincident, len(faults(points, triangles)[1])), (0, 2))


@unittest.skipUnless(kernel_available(), "the native SDF kernel is not built")
class PlainExportFaultTests(unittest.TestCase):
    """The fixtures show the reported faults when exported as before."""

    def setUp(self):
        plainly(self)

    def test_parts_meshed_on_one_grid_fall_apart_when_merged(self):
        result, output = built(MASKS)
        report, folder = native(output, result, "export", cellSize=CELL)
        objects = read_3mf(folder / "model.3mf")[1]
        points, triangles, coincident = merged(objects)
        found, volumes = faults(points, triangles)
        self.assertGreater(coincident, 100)
        self.assertGreater(found["unpaired"], 100)
        self.assertGreater(len(volumes), 100)  # "noise shells"
        self.assertGreater(sum(facing_inward(shape, vertices, triangles)
                               for shape, (_, _, vertices, triangles) in zip(shapes(MASKS), objects)), 50)

    def test_the_writer_refuses_edges_that_do_not_join_two_triangles(self):
        result, output = built(FEATHER)
        with self.assertRaisesRegex(Exception, "Part 1 has surfaces that touch along an edge"):
            native(output, result, "export", cellSize=CELL)


if __name__ == "__main__":
    unittest.main()
