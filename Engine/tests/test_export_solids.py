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
What those meshes still held, no reader of one object could miss: triangles
passing through each other, edges a hundredth of a micron long and vertices
closer than any tolerance a reader shares them within. Exports keep vertices
EXPORT_SPACING apart in an object and half of it between objects.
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
HOLLOW = """
result = [sphere(10) - sphere(6), sphere(10, center=(15, 0, 0))]
"""
# Meshes that pass through themselves: a skin thinner than its cells, balls smaller than theirs, and a
# feather edge at coarse cells, whose small shells repairs thin to specks.
SKIN = dict(shape=lambda: radsdf.ellipsoid((1.0677, 1.4152, 0.6281))
            - radsdf.ellipsoid((1.0677, 1.4152, 0.6281)).offset(-0.0277652), cell=0.15, max_depth=2)
COARSE = dict(shape=lambda: sphere(3.55787) - sphere(4.62265, center=(0, 0, 2.48551)), cell=0.4, max_depth=1)
BALLS = dict(shape=lambda: union(*(sphere(radius, center=center) for radius, center in (
            (0.189539, (0.153308, 0.297214, -0.256768)),
            (0.113089, (-0.229937, 0.061804, 0.126187)),
            (0.0377813, (-0.283269, -0.117775, 0.145914)),
            (0.0560874, (0.550541, -0.487856, 0.224875)),
            (0.172528, (-0.570955, 0.346091, 0.537713)),
            (0.118109, (0.337272, -0.0156939, -0.206447)),
            (0.178655, (-0.190739, -0.285795, 0.56482)),
            (0.141063, (0.239369, 0.5508, 0.204674)),
            (0.0730044, (-0.441958, -0.395147, -0.0559321)),
            (0.0693814, (0.499678, 0.249712, -0.562318)),
            (0.0719493, (0.256641, -0.511743, -0.503485)),
            (0.0687945, (0.3499, 0.148691, -0.168205)),
            (0.146375, (-0.265515, 0.300813, -0.418661)),
            (0.095408, (-0.407717, 0.0144982, -0.494614)),
            (0.0473249, (-0.576238, 0.300702, -0.473731)),
            (0.0341548, (0.203388, -0.0553707, 0.04264))))), cell=0.1, max_depth=0, lattice=7)
CELL = 0.25
CLEAN = {"coincident": 0, "unused": 0, "flat": 0, "unpaired": 0, "pinched": 0, "crossing": 0, "close": 0, "low": 0}
SPACING = sdf_ops.EXPORT_SPACING   # between the vertices of a mesh
APART = sdf_ops.EXPORT_SPACING / 2  # between the vertices of a file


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


def faults(vertices, triangles, spacing=0.0):
    report = mesh_faults(vertices, triangles, spacing)
    return {key: report[key] for key in CLEAN}, report["volumes"]


def facing_inward(shape, vertices, triangles):
    """Triangles whose normal opposes the field's at their centroid."""
    corners = vertices[triangles]
    normals = np.cross(corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0])
    return int(np.sum(np.einsum("ij,ij->i", normals, shape.gradient(corners.mean(axis=1))) < 0))


def merged(objects, grid=None):
    """(points, triangles, positions shared by objects) of a file's objects
    as one mesh with vertices shared by position, after rounding them to
    multiples of `grid` when given."""
    vertices = np.concatenate([vertices for _, _, vertices, _ in objects])
    if grid:
        vertices = np.round(vertices / grid) * grid
    offsets = np.cumsum([0] + [len(vertices) for _, _, vertices, _ in objects])
    triangles = np.concatenate([triangles + offset for (_, _, _, triangles), offset in zip(objects, offsets)])
    points, index = np.unique(vertices, axis=0, return_inverse=True)
    return points, index.reshape(-1)[triangles], len(vertices) - len(points)


def tetrahedron(corner, reach):
    """(points, faces) of the tetrahedron with a vertex at `corner` and
    edges of `reach` from it along the axes (facing outward for reach > 0)."""
    points = np.array([corner] + [np.add(corner, np.eye(3)[axis] * reach) for axis in range(3)], dtype=np.float32)
    return points, np.array([[0, 2, 1], [0, 1, 3], [0, 3, 2], [1, 2, 3]])


def plainly(test):
    """Exports as they were: every object on one grid, as extracted, written
    where it was meshed."""
    original = sdf_ops.Source.native_mesh

    def plain(self, solid, cell, threads, **options):
        return original(self, solid, cell, threads, **{**options, "lattice": 0, "solid_finish": False, "spacing": 0.0})

    for patch in (mock.patch.object(sdf_ops.Source, "native_mesh", plain),
                  mock.patch.object(sdf_ops, "separate_objects", lambda objects, faces, spacing: 0)):
        patch.start()
        test.addCleanup(patch.stop)


class SeparateObjectsTests(unittest.TestCase):
    def distances(self, objects):
        points = np.concatenate(objects).astype(np.float64)
        owners = np.repeat(np.arange(len(objects)), [len(points) for points in objects])
        apart = np.linalg.norm(points[:, None] - points[None], axis=2)
        return apart[owners[:, None] != owners[None]]

    def test_a_vertex_at_another_objects_vertex_moves_toward_its_own_neighbours(self):
        (first, faces), (second, _) = tetrahedron((5, 5, 5), 1), tetrahedron((5, 5, 5), -1)
        objects = [first.copy(), second.copy()]
        self.assertEqual(sdf_ops.separate_objects(objects, [faces, faces], 0.002), 0)
        self.assertEqual(objects[0].tobytes(), first.tobytes())
        self.assertEqual(objects[1][1:].tobytes(), second[1:].tobytes())
        moved = objects[1][0].astype(np.float64) - (5, 5, 5)
        self.assertAlmostEqual(float(np.linalg.norm(moved)), sdf_ops.EXPORT_APART * 0.002, delta=2e-6)
        self.assertTrue((moved < 0).all(), "Into its own tetrahedron.")
        self.assertEqual({points.dtype for points in objects}, {np.dtype(np.float32)})

    def test_a_vertex_close_to_another_objects_moves_straight_away(self):
        (first, faces), (second, _) = tetrahedron((0, 0, 0), 1), tetrahedron((-0.0005, 0, 0), -1)
        objects = [first.copy(), second.copy()]
        self.assertEqual(sdf_ops.separate_objects(objects, [faces, faces], 0.002), 0)
        self.assertEqual(objects[0].tobytes(), first.tobytes())
        np.testing.assert_allclose(objects[1][0], (-sdf_ops.EXPORT_APART * 0.002, 0, 0), atol=1e-9)
        self.assertGreaterEqual(float(self.distances(objects).min()), 0.002)

    def test_every_object_at_one_corner_ends_apart_from_the_others(self):
        objects, faces = zip(*(tetrahedron((1, 2, 3), reach) for reach in (1, -1, 2, -3)))
        objects = [points.copy() for points in objects]
        for index in (2, 3):  # other directions
            objects[index][1:] = objects[index][1:] * (1, -1, 1) + (0, 4, 0)
        self.assertEqual(sdf_ops.separate_objects(objects, list(faces), 0.002), 0)
        self.assertGreaterEqual(float(self.distances(objects).min()), 0.002)
        self.assertLess(max(float(np.abs(points[0] - (1, 2, 3)).max()) for points in objects), 0.01)

    def test_a_vertex_stays_when_moving_would_turn_its_triangles(self):
        # A tetrahedron lower than the step: its corner would pass through its base.
        (large, faces), (first, _), (second, _) = (tetrahedron((0, 0, 0), reach) for reach in (1, 0.003, -0.003))
        objects = [first.copy(), second.copy()]
        self.assertEqual(sdf_ops.separate_objects(objects, [faces, faces], 0.002), 1, "The pair it could not part.")
        self.assertEqual([points.tobytes() for points in objects], [first.tobytes(), second.tobytes()])
        # The other object's vertex moves instead when it can.
        objects = [large.copy(), second.copy()]
        self.assertEqual(sdf_ops.separate_objects(objects, [faces, faces], 0.002), 0)
        self.assertEqual(objects[1].tobytes(), second.tobytes())
        self.assertAlmostEqual(float(np.linalg.norm(objects[0][0])), sdf_ops.EXPORT_APART * 0.002, delta=2e-6)
        self.assertEqual(objects[0][1:].tobytes(), large[1:].tobytes())

    def test_a_vertex_does_not_move_through_its_own_object(self):
        # A flat bipyramid one spacing thick under another object's corner: straight away is through its far side.
        spacing, ring = 0.002, [(np.cos(angle), np.sin(angle), 0.0) for angle in np.linspace(0, 2 * np.pi, 7)[:-1]]
        thin = np.array(ring + [(0.3, 0.0, 0.001), (-0.3, 0.0, -0.001)], dtype=np.float32)
        faces = np.array([face for i in range(6) for face in ([i, (i + 1) % 6, 6], [(i + 1) % 6, i, 7])])
        above, above_faces = tetrahedron((0.3, 0.0, 0.0012), 0.5)
        objects = [above.copy(), thin.copy()]
        self.assertEqual(mesh_faults(thin.astype(np.float64), faces)["crossing"], 0)
        self.assertEqual(sdf_ops.separate_objects(objects, [above_faces, faces], spacing), 0)
        self.assertEqual(mesh_faults(objects[1].astype(np.float64), faces)["crossing"], 0)
        self.assertGreater(float(objects[1][6, 2]), 0, "The apex stays above the far side.")
        self.assertGreaterEqual(float(self.distances(objects).min()), spacing)

    def test_whatever_the_objects_no_triangle_turns_or_lowers_and_none_comes_to_cross(self):
        random = np.random.default_rng(7)
        spacing = 0.002
        for _ in range(300):
            objects, faces = [], []
            for _ in range(int(random.integers(2, 6))):
                # Tetrahedra of any size and shape with a corner within a spacing or two of the origin.
                points = np.vstack([random.normal(0, spacing, 3), random.normal(0, 10 ** random.uniform(-3, 0), (3, 3))])
                triangles = np.array([[0, 2, 1], [0, 1, 3], [0, 3, 2], [1, 2, 3]])
                if np.dot(np.cross(points[1] - points[0], points[2] - points[0]), points[3] - points[0]) < 0:
                    triangles = triangles[:, ::-1]
                objects.append(points.astype(np.float32))
                faces.append(triangles)
            before = [points.copy() for points in objects]
            left = sdf_ops.separate_objects(objects, faces, spacing)
            close = int(np.sum(self.distances(objects) < spacing)) // 2
            self.assertEqual(left, close)
            for first, points, triangles in zip(before, objects, faces):
                normals, heights = [], []
                for corners in (first[triangles].astype(np.float64), points[triangles].astype(np.float64)):
                    normals.append(np.cross(corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0]))
                    heights.append(np.linalg.norm(normals[-1], axis=1)
                                   / np.linalg.norm(corners - np.roll(corners, 1, axis=1), axis=2).max(axis=1))
                self.assertTrue((np.einsum("ij,ij->i", *normals) > 0).all())
                self.assertTrue((heights[1] >= np.minimum(heights[0], spacing) * (1 - 1e-6)).all())
                self.assertEqual(mesh_faults(points.astype(np.float64), triangles)["crossing"], 0)

    def test_objects_apart_and_single_objects_stay_as_they_are(self):
        (first, faces), (second, _) = tetrahedron((0, 0, 0), 1), tetrahedron((-0.0021, 0, 0), -1)
        for objects, spacing in (([first.copy()], 0.002), ([first.copy(), second.copy()], 0.002),
                                 ([first.copy(), first.copy()], 0.0),
                                 ([np.zeros((0, 3), np.float32), np.zeros((0, 3), np.float32)], 0.002)):
            before = [points.tobytes() for points in objects]
            self.assertEqual(sdf_ops.separate_objects(objects, [faces[:len(points)] for points in objects], spacing), 0)
            self.assertEqual([points.tobytes() for points in objects], before)


@unittest.skipUnless(kernel_available(), "the native SDF kernel is not built")
class SolidMeshTests(unittest.TestCase):
    """Graph.native_mesh(solid=, lattice=, spacing=) and NativeMesh.mesh(simplify, spacing)."""

    def mesh(self, shape, simplify=None, cell=CELL, spacing=0.0, threads=2, **options):
        """The shape's mesh, its vertices `spacing` apart as it is returned."""
        graph = radsdf.Graph(shape)
        self.addCleanup(graph.close)
        native = graph.native_mesh(graph.roots[0], cell_size=cell, threads=threads, tolerance=0.02,
                                   spacing=0.0 if simplify else spacing, **options)
        return native.mesh(simplify, spacing)

    def test_a_feather_edge_meshes_as_one_shell_of_distinct_vertices(self):
        part = shapes(FEATHER)[0]
        found, volumes = faults(*shared(self.mesh(part)))
        self.assertGreater(len(volumes), 100, "The fixture meshes with specks.")
        self.assertGreater(found["unpaired"], 100, "Sharing by position rejoins the fixture's separated sheets.")
        self.assertGreater(found["crossing"], 20)
        self.assertGreater(facing_inward(part, *shared(self.mesh(part))), 200)
        for simplify in (None, 0.01):
            with self.subTest(simplify=simplify):
                mesh = self.mesh(part, simplify, solid=True, spacing=SPACING)
                self.assertEqual((mesh.stats["boundary_edges"], mesh.stats["nonmanifold_edges"]), (0, 0))
                self.assertEqual(mesh.stats["components"], 1)
                vertices, triangles = shared(mesh)
                found, volumes = faults(vertices, triangles, SPACING)
                self.assertEqual(found, CLEAN)
                self.assertEqual(len(volumes), 1)
                # The specks held no volume to speak of.
                self.assertAlmostEqual(volumes[0] / self.mesh(part).stats["volume"], 1, delta=1e-3)
                self.assertLess(facing_inward(part, vertices, triangles), 0.001 * len(triangles))

    def test_a_solid_mesh_does_not_pass_through_itself(self):
        for label, fixture, crossing in (("skin", SKIN, 3), ("balls", BALLS, 3), ("coarse", COARSE, 30)):
            options = {key: value for key, value in fixture.items() if key != "shape"}
            with self.subTest(fixture=label):
                plain = mesh_faults(*shared(self.mesh(fixture["shape"](), **options)), SPACING)
                self.assertGreater(plain["crossing"], crossing, "The fixture meshes passing through itself.")
                for simplify in (None, 0.01):
                    mesh = self.mesh(fixture["shape"](), simplify, solid=True, spacing=SPACING, **options)
                    self.assertEqual((mesh.stats["boundary_edges"], mesh.stats["nonmanifold_edges"]), (0, 0))
                    self.assertEqual(faults(*shared(mesh), SPACING)[0], CLEAN)

    def test_shells_that_repairs_thin_to_specks_go_too(self):
        options = {key: value for key, value in COARSE.items() if key != "shape"}
        self.assertGreater(len(faults(*shared(self.mesh(COARSE["shape"](), **options)))[1]), 5)
        for simplify in (None, 0.01):
            _, volumes = faults(*shared(self.mesh(COARSE["shape"](), simplify, solid=True, spacing=SPACING, **options)))
            self.assertEqual(len(volumes), 1)
            self.assertGreater(volumes[0], 0)

    def test_parts_cut_from_one_body_mesh_clean(self):
        # Tangles, low triangles and close vertices where a wall is thinner than the cells.
        for index, part in enumerate(shapes(MASKS)[:2]):
            with self.subTest(part=index):
                plain = mesh_faults(*shared(self.mesh(part)), SPACING)
                self.assertGreater(plain["crossing"] + plain["low"] + plain["close"], 0,
                                   "The fixture meshes with what a solid mesh must not hold.")
                for simplify in (None, 0.01):
                    found, volumes = faults(*shared(self.mesh(part, simplify, solid=True, spacing=SPACING)), SPACING)
                    self.assertEqual((found, len(volumes)), (CLEAN, 1))

    def test_without_a_spacing_only_vertices_at_one_position_part(self):
        part = shapes(FEATHER)[0]
        for simplify in (None, 0.01):
            vertices, triangles = shared(self.mesh(part, simplify, solid=True))
            self.assertEqual(faults(vertices, triangles)[0], CLEAN)
            self.assertGreater(mesh_faults(vertices, triangles, SPACING)["close"], 0)

    def test_a_spacing_beyond_the_cell_is_refused(self):
        part = shapes(FEATHER)[0]
        for simplify in (None, 0.01):
            with self.assertRaisesRegex(SDFError, "spacing must be between 0 and the cell size"):
                self.mesh(part, simplify, solid=True, spacing=2 * CELL)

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
        for shape, options in ((shapes(FEATHER)[0], {}), (COARSE["shape"](), {"cell": 0.4, "max_depth": 1}),
                               (SKIN["shape"](), {"cell": 0.15, "max_depth": 2})):
            for simplify in (None, 0.01):
                meshes = [self.mesh(shape, simplify, solid=True, spacing=SPACING, threads=threads, **options)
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
                    found, volumes = faults(vertices, triangles, APART)
                    self.assertEqual(found, CLEAN)
                    self.assertEqual(len(volumes), 1)
                    self.assertGreater(volumes[0], 0)

    def test_parts_that_touch_share_no_vertices_so_a_merged_file_keeps_its_shells(self):
        points, triangles, coincident = merged(self.export(MASKS))
        found, volumes = faults(points, triangles, APART)
        # Parts that touch approximate one surface with a mesh each, and those pass through each other there.
        del found["crossing"]
        self.assertEqual((coincident, found, len(volumes)), (0, {key: 0 for key in found}, 3))

    def test_a_reader_that_rounds_vertices_to_microns_reads_the_same_solids(self):
        for label, script, shells in (("masks", MASKS, 3), ("feather", FEATHER, 2), ("bricks", BRICKS, 3)):
            with self.subTest(fixture=label):
                objects = self.export(script)
                points, triangles, coincident = merged(objects, grid=1e-3)
                report = mesh_faults(points, triangles)
                self.assertEqual(coincident, 0)
                self.assertEqual({key: report[key] for key in ("flat", "unpaired", "pinched")},
                                 {"flat": 0, "unpaired": 0, "pinched": 0})
                self.assertEqual(len(report["volumes"]), shells)

    def test_parts_that_share_sharp_corners_share_no_vertices_either(self):
        objects = self.export(BRICKS)
        points, triangles, coincident = merged(objects)
        found, volumes = faults(points, triangles, APART)
        self.assertEqual((coincident, found, len(volumes)), (0, CLEAN, 3))
        for (_, _, vertices, _), size in zip(objects, ((10, 10, 10), (10, 10, 10), (20, 10, 10))):
            self.assertEqual(len(vertices), 8)
            # A corner moved by little more than the spacing between objects.
            extent = vertices.max(axis=0) - vertices.min(axis=0)
            self.assertLessEqual(float(np.abs(extent - size).max()), 2 * sdf_ops.EXPORT_APART * APART)
        with mock.patch.object(sdf_ops, "separate_objects", lambda objects, faces, spacing: 0):
            points, triangles, coincident = merged(self.export(BRICKS))
        self.assertGreaterEqual(coincident, 6, "The bricks share corners where they were meshed.")
        self.assertGreater(faults(points, triangles)[0]["unpaired"], 0)

    def test_a_sealed_cavity_is_a_shell_that_faces_into_it_and_parts_that_overlap_stay_whole(self):
        # What the design holds, the file holds: other software may object to either, the mesh is sound.
        hollow, ball = self.export(HOLLOW)
        found, volumes = faults(*hollow[2:], APART)
        self.assertEqual((found, len(volumes)), (CLEAN, 2))
        self.assertAlmostEqual(volumes[0] / (4 / 3 * np.pi * 10 ** 3), 1, delta=2e-3)
        self.assertAlmostEqual(volumes[1] / (4 / 3 * np.pi * 6 ** 3), -1, delta=2e-3)
        found, volumes = faults(*ball[2:], APART)
        self.assertEqual((found, len(volumes)), (CLEAN, 1))
        self.assertAlmostEqual(volumes[0] / (4 / 3 * np.pi * 10 ** 3), 1, delta=2e-3)
        points, triangles, coincident = merged([hollow, ball])
        report = mesh_faults(points, triangles, APART)
        self.assertEqual((coincident, report["close"], report["unpaired"], len(report["volumes"])), (0, 0, 0, 3))
        self.assertGreater(report["crossing"], 0, "The ball passes through the hollow part's wall.")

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
        each = [mesh_faults(vertices, triangles, APART) for _, _, vertices, triangles in objects]
        self.assertGreater(sum(report["crossing"] for report in each), 0)
        self.assertGreater(sum(report["low"] for report in each), 0)

    def test_the_writer_refuses_edges_that_do_not_join_two_triangles(self):
        result, output = built(FEATHER)
        with self.assertRaisesRegex(Exception, "Part 1 has surfaces that touch along an edge"):
            native(output, result, "export", cellSize=CELL)


if __name__ == "__main__":
    unittest.main()
