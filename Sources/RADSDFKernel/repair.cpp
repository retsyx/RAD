// Finishing a closed surface as a solid for other software (3MF export).
//
// A reader of an exported mesh shares vertices by position and takes every
// shell for a body, so the surface must not hold what a mesh that is closed
// by its indices may:
// - Specks: shells thinner than the tolerance, which the field forms where
//   two surfaces all but coincide. A shell (but the largest) whose mean
//   half thickness, 3 |volume| / area (a ball's radius, a cube's half side),
//   is within the tolerance is dropped.
// - Folds: triangles facing against the field normal at their centroid,
//   which dual contouring leaves where a leaf's vertex falls back to its
//   box. An edge of such a triangle collapses or flips, or one of its
//   vertices moves toward the centre of its neighbours and back onto the
//   surface, when that leaves fewer such triangles there, turns no other
//   against the field and keeps the changed triangles as close to the
//   surface as the tolerance, or as they were.
// - Coincident vertices: extraction separates sheets that touch by copying
//   their vertex. A copy joined to its original by an edge merges into it;
//   any other moves toward the centre of its neighbours, so sharing vertices
//   by position does not join the sheets again.
// Operations run one at a time in index order; only measurements run on the
// threads, so nothing depends on their count.
#include "mesh.h"

#include <algorithm>
#include <cstring>
#include <numeric>

namespace rsdf {
namespace {

constexpr uint32_t kNone = UINT32_MAX;
constexpr size_t kChunk = 4096;
constexpr size_t kMaxFan = 256;         // triangles around a vertex an operation may change
constexpr int kUntanglePasses = 8;
constexpr int kSeparatePasses = 4;
constexpr double kDegenerate = 1e-12;   // doubled area over summed squared sides of a triangle with no normal
constexpr double kSliver = 1e-3;        // a changed triangle of lower quality must not get worse
constexpr double kSteps[] = {1.0, 0.5, 0.25};  // parts of the way to the centre of its neighbours a vertex moves
constexpr int kNudges = 8;              // lengths (each an eighth of the last) the last resort step apart tries

inline uint32_t next3(uint32_t c) { return c % 3 == 2 ? c - 2 : c + 1; }
inline uint32_t prev3(uint32_t c) { return c % 3 == 0 ? c + 2 : c - 1; }

inline double dot3(const double *a, const double *b) { return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]; }

inline double distance2(const double *a, const double *b) {
    const double d[3] = {a[0] - b[0], a[1] - b[1], a[2] - b[2]};
    return dot3(d, d);
}

// Unnormalised normal (twice the area vector) of triangle a, b, c.
inline void facet(const double *a, const double *b, const double *c, double *out) {
    const double u[3] = {b[0] - a[0], b[1] - a[1], b[2] - a[2]}, v[3] = {c[0] - a[0], c[1] - a[1], c[2] - a[2]};
    out[0] = u[1] * v[2] - u[2] * v[1];
    out[1] = u[2] * v[0] - u[0] * v[2];
    out[2] = u[0] * v[1] - u[1] * v[0];
}

inline bool same_point(const double *a, const double *b) { return a[0] == b[0] && a[1] == b[1] && a[2] == b[2]; }

// A triangle against its reference normal.
struct Shape {
    double facing;    // cosine to the reference (1 without one)
    double quality;   // 4 sqrt(3) area over the summed squared sides: 1 for an equilateral triangle
    bool degenerate;  // no normal

    bool bad() const { return degenerate || facing < 0; }
};

Shape shape(const double *a, const double *b, const double *c, const double *reference) {
    double n[3];
    facet(a, b, c, n);
    const double length = std::sqrt(dot3(n, n));
    const double sides = distance2(a, b) + distance2(b, c) + distance2(c, a);
    Shape out{1.0, 0.0, !(length > kDegenerate * sides)};
    if (out.degenerate) return out;
    out.quality = 3.4641016151377544 * length / sides;
    if (dot3(reference, reference) > 0) out.facing = dot3(n, reference) / length;
    return out;
}

class Repairer {
public:
    Repairer(const MeshField &field, const RepairSettings &settings, Surface &surface)
        : field_(field), s_(settings), m_(surface), pos_(surface.positions), tri_(surface.triangles),
          nv_(surface.positions.size() / 3), nt_(surface.triangles.size() / 3) {}

    RepairReport run() {
        if (!nt_) return report_;
        if (nt_ >= UINT32_MAX / 3 || nv_ >= UINT32_MAX) throw Error("the mesh is too large to repair");
        for (uint32_t v : tri_)
            if (v >= nv_) throw Error("the mesh references a missing vertex");
        // The finished mesh holds single-precision positions: work on those.
        for (double &value : pos_) value = static_cast<double>(static_cast<float>(value));
        reference_normals();
        drop_specks();
        build_corners();
        touched_.assign(nt_, 0);
        moved_.assign(nv_, 0);
        untangle();
        separate();
        finish();
        return report_;
    }

private:
    const double *at(uint32_t v) const { return &pos_[3 * size_t(v)]; }
    bool alive(size_t t) const { return tri_[3 * t] != kNone; }
    bool sharp(uint32_t v) const { return m_.marks.size() == nv_ && (m_.marks[v] & kSharpVertex); }

    Shape shape_of(size_t t) const {
        return shape(at(tri_[3 * t]), at(tri_[3 * t + 1]), at(tri_[3 * t + 2]), &ref_[3 * t]);
    }

    void centroid(size_t t, double *p) const {
        for (int a = 0; a < 3; ++a) p[a] = (at(tri_[3 * t])[a] + at(tri_[3 * t + 1])[a] + at(tri_[3 * t + 2])[a]) / 3;
    }

    // Interior normals from extraction (taken over until finish() returns
    // them), or the field's at every centroid.
    void reference_normals() {
        if (m_.interior_normals.size() == 3 * nt_) {
            ref_.swap(m_.interior_normals);
        } else {
            ref_ = gradients(field_, nt_, s_.gradient_step, s_.threads, s_.spatial_order,
                             [&](size_t t, double *p) { centroid(t, p); });
        }
    }

    // ------------------------------------------------------------ specks

    void drop_specks() {
        std::vector<uint32_t> parent(nv_);
        std::iota(parent.begin(), parent.end(), 0u);
        auto root = [&](uint32_t v) {
            while (parent[v] != v) v = parent[v] = parent[parent[v]];
            return v;
        };
        for (size_t t = 0; t < nt_; ++t)
            for (int k = 0; k < 2; ++k) {
                const uint32_t a = root(tri_[3 * t + k]), b = root(tri_[3 * t + k + 1]);
                if (a != b) parent[std::max(a, b)] = std::min(a, b);
            }
        // Shells in order of their first vertex, with the volume they enclose
        // (about their first vertex, for accuracy) and their area.
        std::vector<uint32_t> shell(nv_, kNone);
        uint32_t shells = 0;
        for (size_t v = 0; v < nv_; ++v)
            if (root(static_cast<uint32_t>(v)) == v) shell[v] = shells++;
        if (shells < 2) return;
        std::vector<double> volume(shells, 0.0), area(shells, 0.0);
        std::vector<uint32_t> origin(shells, kNone);
        for (size_t t = 0; t < nt_; ++t) {
            const uint32_t s = shell[root(tri_[3 * t])];
            if (origin[s] == kNone) origin[s] = tri_[3 * t];
            const double *o = at(origin[s]);
            double n[3], q[3];
            facet(at(tri_[3 * t]), at(tri_[3 * t + 1]), at(tri_[3 * t + 2]), n);
            for (int a = 0; a < 3; ++a) q[a] = at(tri_[3 * t])[a] - o[a];
            volume[s] += dot3(q, n) / 6;
            area[s] += 0.5 * std::sqrt(dot3(n, n));
        }
        uint32_t largest = kNone;  // of the shells with triangles (a vertex no triangle uses is none)
        for (uint32_t s = 0; s < shells; ++s)
            if (origin[s] != kNone && (largest == kNone || std::fabs(volume[s]) > std::fabs(volume[largest]))) largest = s;
        std::vector<uint8_t> speck(shells, 0);
        for (uint32_t s = 0; s < shells; ++s)
            if (s != largest && origin[s] != kNone && 3 * std::fabs(volume[s]) <= s_.tolerance * area[s]) {
                speck[s] = 1;
                ++report_.specks;
            }
        if (!report_.specks) return;
        for (size_t t = 0; t < nt_; ++t)
            if (speck[shell[root(tri_[3 * t])]]) {
                tri_[3 * t] = tri_[3 * t + 1] = tri_[3 * t + 2] = kNone;
                ++report_.removed;
            }
    }

    // ------------------------------------------------------------ topology

    // The opposite-corner table (opp_[c] is the corner across the edge
    // opposite c, or kNone where that edge is a boundary, non-manifold or
    // inconsistently oriented) and a corner at every vertex in use.
    void build_corners() {
        std::vector<uint32_t> first(nv_ + 1, 0), corners;
        for (size_t c = 0; c < tri_.size(); ++c)
            if (tri_[c] != kNone) ++first[tri_[c] + 1];
        for (size_t v = 0; v < nv_; ++v) first[v + 1] += first[v];
        corners.resize(first[nv_]);
        std::vector<uint32_t> fill(first.begin(), first.end() - 1);
        for (size_t c = 0; c < tri_.size(); ++c)
            if (tri_[c] != kNone) corners[fill[tri_[c]]++] = static_cast<uint32_t>(c);
        opp_.assign(tri_.size(), kNone);
        corner_of_.assign(nv_, kNone);
        parallel_chunks(chunks_of(nv_, kChunk), s_.threads, [&](size_t chunk) {
            const size_t end = std::min(nv_, (chunk + 1) * kChunk);
            for (size_t v = chunk * kChunk; v < end; ++v) {
                if (first[v] < first[v + 1]) corner_of_[v] = corners[first[v]];
                for (uint32_t i = first[v]; i < first[v + 1]; ++i) {
                    // The directed edge v -> b, opposite corner prev3(c), and its twin b -> v.
                    const uint32_t c = corners[i], b = tri_[next3(c)];
                    bool unique = b != v;
                    for (uint32_t j = first[v]; j < first[v + 1] && unique; ++j)
                        unique = j == i || tri_[next3(corners[j])] != b;
                    uint32_t twin = kNone, twins = 0;
                    for (uint32_t j = first[b]; j < first[b + 1]; ++j)
                        if (tri_[next3(corners[j])] == v) {
                            twin = corners[j];
                            ++twins;
                        }
                    if (unique && twins == 1) opp_[prev3(c)] = prev3(twin);
                }
            }
        });
    }

    // Walks the triangles around the vertex of corner `start` (counter-
    // clockwise seen from outside), appending their corners at that vertex
    // to `out` when given. Returns the triangle count, or 0 when the walk
    // meets a boundary or exceeds `limit` triangles.
    size_t walk(uint32_t start, std::vector<uint32_t> *out, size_t limit) const {
        uint32_t c = start;
        size_t n = 0;
        do {
            if (++n > limit) return 0;
            if (out) out->push_back(c);
            const uint32_t o = opp_[next3(c)];
            if (o == kNone) return 0;
            c = next3(o);
        } while (c != start);
        return n;
    }

    // The corner of triangle t at vertex v.
    uint32_t corner_at(uint32_t t, uint32_t v) const {
        for (uint32_t c = 3 * t; c < 3 * t + 3; ++c)
            if (tri_[c] == v) return c;
        return kNone;
    }

    // ------------------------------------------------------------ field

    // The largest |f| at `count` points (3 each).
    double largest_value(const std::vector<double> &points) {
        const size_t count = points.size() / 3;
        x_.resize(count);
        y_.resize(count);
        z_.resize(count);
        f_.resize(count);
        for (size_t i = 0; i < count; ++i) {
            x_[i] = points[3 * i];
            y_[i] = points[3 * i + 1];
            z_[i] = points[3 * i + 2];
        }
        field_.evaluate(static_cast<int>(count), x_.data(), y_.data(), z_.data(), f_.data());
        double largest = 0;
        for (size_t i = 0; i < count; ++i) largest = std::fmax(largest, std::fabs(f_[i]));
        return std::isnan(largest) ? INFINITY : largest;
    }

    void add_centroid(const double *a, const double *b, const double *c, std::vector<double> &points) const {
        for (int k = 0; k < 3; ++k) points.push_back((a[k] + b[k] + c[k]) / 3);
    }

    // Whether the changed triangles lie as close to the surface as the
    // tolerance, or as the triangles they replace did.
    bool close_enough() { return largest_value(new_points_) <= std::fmax(s_.tolerance, largest_value(old_points_)); }

    // ------------------------------------------------------------ operations

    // Collapses the edge (tri[c], tri[next3(c)]): drop merges into keep,
    // which stays. `zero`: the two share a position, so no triangle changes
    // shape. Otherwise the collapse must leave fewer bad triangles around
    // drop and no good one bad, and stay close to the surface.
    bool collapse(uint32_t c, bool drop_first, bool zero) {
        const uint32_t a = tri_[c], b = tri_[next3(c)];
        const uint32_t drop = drop_first ? a : b, keep = drop_first ? b : a;
        const uint32_t cx = prev3(c), oc = opp_[cx];
        if (oc == kNone) return false;
        const uint32_t x = tri_[cx], y = tri_[oc], ta = c / 3, tb = oc / 3;
        if (x == y) return false;
        const uint32_t cd = drop_first ? c : next3(c), ck = drop_first ? next3(c) : c;
        fd_.clear();
        fk_.clear();
        const size_t nd = walk(cd, &fd_, kMaxFan);
        const size_t nk = nd ? walk(ck, &fk_, kMaxFan) : 0;
        if (!nd || !nk) return false;
        // The link condition: drop and keep share exactly the neighbours x and y.
        size_t common = 0;
        for (size_t i = 0; i < nd; ++i) {
            const uint32_t w = tri_[next3(fd_[i])];
            for (size_t j = 0; j < nk; ++j)
                if (tri_[next3(fk_[j])] == w) {
                    if (w != x && w != y) return false;
                    ++common;
                }
        }
        // keep, x and y keep at least three triangles each.
        if (common != 2 || nd + nk < 7 || walk(cx, nullptr, kMaxFan) < 4 || walk(oc, nullptr, kMaxFan) < 4) return false;
        const double *pk = at(keep);
        if (!zero) {
            int before = 0, after = 0;
            old_points_.clear();
            new_points_.clear();
            for (size_t i = 0; i < nd; ++i) {
                const uint32_t corner = fd_[i], t = corner / 3;
                const double *w1 = at(tri_[next3(corner)]), *w2 = at(tri_[prev3(corner)]);
                const Shape was = shape_of(t);
                before += was.bad();
                add_centroid(at(drop), w1, w2, old_points_);
                if (t == ta || t == tb) continue;
                const Shape now = shape(pk, w1, w2, &ref_[3 * size_t(t)]);
                if (now.degenerate || (now.facing < 0 && !was.bad())) return false;
                if (now.quality < kSliver && now.quality < was.quality) return false;
                after += now.facing < 0;
                add_centroid(pk, w1, w2, new_points_);
                for (int k = 0; k < 3; ++k) new_points_.push_back(0.5 * (pk[k] + w1[k]));  // its edge from keep
            }
            if (after >= before || !close_enough()) return false;
        }
        // The triangles across each removed triangle's two other sides become neighbours.
        const uint32_t cdb = tri_[next3(oc)] == drop ? next3(oc) : prev3(oc);
        const uint32_t ckb = cdb == next3(oc) ? prev3(oc) : next3(oc);
        const uint32_t beside_x = opp_[cd] / 3, beside_y = opp_[cdb] / 3;
        auto join = [&](uint32_t u, uint32_t v) {
            const uint32_t ou = opp_[u], ov = opp_[v];
            opp_[ou] = ov;
            opp_[ov] = ou;
        };
        join(cd, ck);
        join(cdb, ckb);
        for (size_t i = 0; i < nd; ++i) {
            const uint32_t t = fd_[i] / 3;
            if (t == ta || t == tb) continue;
            tri_[fd_[i]] = keep;
            touched_[t] = 1;
            corner_of_[keep] = fd_[i];
        }
        for (uint32_t t : {ta, tb}) tri_[3 * t] = tri_[3 * t + 1] = tri_[3 * t + 2] = kNone;
        corner_of_[drop] = kNone;
        corner_of_[x] = corner_at(beside_x, x);
        corner_of_[y] = corner_at(beside_y, y);
        report_.removed += 2;
        return true;
    }

    // Flips the edge opposite corner c: its two triangles (a, b, e) and
    // (d, e, b) become (a, b, d) and (d, e, a), each facing the field normal
    // at its centroid, when that leaves fewer bad triangles and stays close
    // to the surface.
    bool flip(uint32_t c) {
        const uint32_t o = opp_[c];
        if (o == kNone) return false;
        const uint32_t c1 = next3(c), c2 = prev3(c), o1 = next3(o), o2 = prev3(o);
        const uint32_t a = tri_[c], b = tri_[c1], e = tri_[c2], d = tri_[o], t = c / 3, u = o / 3;
        if (a == d || tri_[o1] != e || tri_[o2] != b) return false;
        // b and e keep three triangles each; a and d are not neighbours yet.
        if (walk(c1, nullptr, kMaxFan) < 4 || walk(c2, nullptr, kMaxFan) < 4) return false;
        fk_.clear();
        if (!walk(c, &fk_, kMaxFan)) return false;
        for (uint32_t corner : fk_)
            if (tri_[next3(corner)] == d) return false;
        const uint32_t beside_a = opp_[c1], beside_c = opp_[o1];
        if (beside_a == kNone || beside_c == kNone || opp_[c2] == kNone || opp_[o2] == kNone) return false;
        const double *pa = at(a), *pb = at(b), *pe = at(e), *pd = at(d);
        const int before = shape_of(t).bad() + shape_of(u).bad();
        // The field normals at the new centroids.
        double x[2], y[2], z[2], nx[2], ny[2], nz[2];
        for (int k = 0; k < 2; ++k) {
            const double *third = k == 0 ? pb : pe;
            x[k] = (pa[0] + pd[0] + third[0]) / 3;
            y[k] = (pa[1] + pd[1] + third[1]) / 3;
            z[k] = (pa[2] + pd[2] + third[2]) / 3;
        }
        batch_gradients(field_.batch(), 2, x, y, z, s_.gradient_step, nx, ny, nz);
        const double first[3] = {nx[0], ny[0], nz[0]}, second[3] = {nx[1], ny[1], nz[1]};
        const Shape one = shape(pa, pb, pd, first), two = shape(pd, pe, pa, second);
        if (one.bad() || two.bad() || !before) return false;
        if (std::fmin(one.quality, two.quality) < kSliver &&
            std::fmin(one.quality, two.quality) < std::fmin(shape_of(t).quality, shape_of(u).quality))
            return false;
        old_points_.clear();
        new_points_.clear();
        add_centroid(pa, pb, pe, old_points_);
        add_centroid(pd, pe, pb, old_points_);
        add_centroid(pa, pb, pd, new_points_);
        add_centroid(pd, pe, pa, new_points_);
        for (int k = 0; k < 3; ++k) new_points_.push_back(0.5 * (pa[k] + pd[k]));
        if (!close_enough()) return false;
        tri_[c2] = d;
        tri_[o2] = a;
        opp_[c] = beside_c;
        opp_[beside_c] = c;
        opp_[o] = beside_a;
        opp_[beside_a] = o;
        opp_[c1] = o1;
        opp_[o1] = c1;
        corner_of_[b] = c1;
        corner_of_[e] = o1;
        std::copy(first, first + 3, &ref_[3 * size_t(t)]);
        std::copy(second, second + 3, &ref_[3 * size_t(u)]);
        touched_[t] = touched_[u] = 1;
        ++report_.flipped;
        return true;
    }

    // Moves vertex v to p when that keeps its triangles sound: none without
    // a normal, none turned against the field that faced it, no sliver made
    // worse, at most `allowed` bad ones, and (`measured`) all as close to
    // the surface as the tolerance or as they were. fk_ holds v's fan.
    bool place(uint32_t v, const double *p, int allowed, bool measured) {
        const double *pv = at(v);
        if (same_point(p, pv)) return false;
        int after = 0;
        old_points_.assign(pv, pv + 3);
        new_points_.assign(p, p + 3);
        for (uint32_t corner : fk_) {
            const double *w1 = at(tri_[next3(corner)]), *w2 = at(tri_[prev3(corner)]);
            const Shape was = shape_of(corner / 3), now = shape(p, w1, w2, &ref_[3 * size_t(corner / 3)]);
            if (now.degenerate || (now.facing < 0 && !was.bad())) return false;
            if (now.quality < kSliver && now.quality < was.quality) return false;
            after += now.facing < 0;
            add_centroid(pv, w1, w2, old_points_);
            add_centroid(p, w1, w2, new_points_);
        }
        if (after > allowed || (measured && !close_enough())) return false;
        std::copy(p, p + 3, &pos_[3 * size_t(v)]);
        for (uint32_t corner : fk_) touched_[corner / 3] = 1;
        if (!moved_[v]) ++report_.moved;
        moved_[v] = 1;
        return true;
    }

    // Moves vertex v toward the centre of its neighbours and from there onto
    // the surface (one Newton step, no longer than the way to the centre).
    // `fewer`: it must leave fewer bad triangles around v; else no more.
    bool relocate(uint32_t v, bool fewer) {
        if (corner_of_[v] == kNone) return false;
        fk_.clear();
        const size_t n = walk(corner_of_[v], &fk_, kMaxFan);
        if (!n) return false;
        double centre[3] = {0, 0, 0};
        int before = 0;
        for (uint32_t corner : fk_) {
            for (int k = 0; k < 3; ++k) centre[k] += at(tri_[next3(corner)])[k] / static_cast<double>(n);
            before += shape_of(corner / 3).bad();
        }
        if (fewer && !before) return false;
        const double start[3] = {at(v)[0], at(v)[1], at(v)[2]}, reach2 = distance2(centre, start);
        const BatchField batch = field_.batch();
        for (double step : kSteps) {
            double p[3], value, normal[3], slope;
            for (int k = 0; k < 3; ++k) p[k] = start[k] + step * (centre[k] - start[k]);
            field_.evaluate(1, &p[0], &p[1], &p[2], &value);
            batch_gradients(batch, 1, &p[0], &p[1], &p[2], s_.gradient_step, &normal[0], &normal[1], &normal[2], &slope);
            if (slope > 0 && std::isfinite(slope) && std::isfinite(value) && value * value <= reach2 * slope * slope)
                for (int k = 0; k < 3; ++k) p[k] -= value / slope * normal[k];
            for (int k = 0; k < 3; ++k) p[k] = static_cast<double>(static_cast<float>(p[k]));
            if (place(v, p, fewer ? before - 1 : before, true)) return true;
        }
        return false;
    }

    // The last resort apart: a step toward the centre of v's neighbours, the
    // longest of an eighth of the way, an eighth of that and so on that
    // keeps v's triangles sound, wherever it leaves the surface.
    bool nudge(uint32_t v) {
        if (corner_of_[v] == kNone) return false;
        fk_.clear();
        const size_t n = walk(corner_of_[v], &fk_, kMaxFan);
        if (!n) return false;
        double centre[3] = {0, 0, 0};
        int before = 0;
        for (uint32_t corner : fk_) {
            for (int k = 0; k < 3; ++k) centre[k] += at(tri_[next3(corner)])[k] / static_cast<double>(n);
            before += shape_of(corner / 3).bad();
        }
        const double start[3] = {at(v)[0], at(v)[1], at(v)[2]};
        double step = 1;
        for (int i = 0; i < kNudges; ++i) {
            step /= 8;
            double p[3];
            for (int k = 0; k < 3; ++k)
                p[k] = static_cast<double>(static_cast<float>(start[k] + step * (centre[k] - start[k])));
            if (place(v, p, before, false)) return true;
        }
        return false;
    }

    // ------------------------------------------------------------ folds

    // Removes bad triangle t: collapses one of its edges (the shortest
    // first, dropping a vertex off sharp features before one on them), flips
    // one, or moves one of its vertices.
    bool fix(uint32_t t) {
        struct Option {
            double key;
            uint32_t corner;
            bool drop_first;
        };
        Option options[6];
        for (uint32_t k = 0; k < 3; ++k) {
            const uint32_t c = 3 * t + k, a = tri_[c], b = tri_[next3(c)];
            const double length2 = distance2(at(a), at(b));
            options[2 * k] = {length2, c, true};
            options[2 * k + 1] = {length2, c, false};
        }
        // Stable: equal keys keep the corner order.
        std::stable_sort(options, options + 6, [&](const Option &p, const Option &q) {
            const bool sp = sharp(tri_[p.drop_first ? p.corner : next3(p.corner)]);
            const bool sq = sharp(tri_[q.drop_first ? q.corner : next3(q.corner)]);
            return sp != sq ? sq : p.key < q.key;
        });
        const uint32_t vertices[3] = {tri_[3 * t], tri_[3 * t + 1], tri_[3 * t + 2]};
        for (const Option &option : options)
            if (collapse(option.corner, option.drop_first, false)) return true;
        for (uint32_t k = 0; k < 3; ++k)
            if (flip(3 * t + k)) return true;
        for (int pass = 0; pass < 2; ++pass)
            for (uint32_t v : vertices)
                if (sharp(v) == (pass == 1) && relocate(v, true)) return true;
        return false;
    }

    void untangle() {
        std::vector<uint32_t> bad;
        for (int pass = 0; pass < kUntanglePasses; ++pass) {
            bad.clear();
            for (size_t t = 0; t < nt_; ++t)
                if (alive(t) && shape_of(t).bad()) bad.push_back(static_cast<uint32_t>(t));
            if (bad.empty()) break;
            bool progress = false;
            for (uint32_t t : bad)
                if (alive(t) && shape_of(t).bad() && fix(t)) progress = true;
            if (!progress) break;
            measure();
        }
    }

    // ------------------------------------------------------------ coincident vertices

    // Pairs (first vertex at a position, a later vertex there), in index order.
    void coincident(std::vector<std::pair<uint32_t, uint32_t>> &pairs) const {
        pairs.clear();
        size_t used = 0;
        for (size_t v = 0; v < nv_; ++v) used += corner_of_[v] != kNone;
        size_t capacity = 16;
        while (capacity < 2 * used + 2) capacity *= 2;
        std::vector<uint32_t> table(capacity, kNone);
        for (size_t v = 0; v < nv_; ++v) {
            if (corner_of_[v] == kNone) continue;
            uint64_t hash = 0x9e3779b97f4a7c15ULL;
            for (int k = 0; k < 3; ++k) {
                const double value = pos_[3 * v + k] + 0.0;  // -0 as 0
                uint64_t bits;
                std::memcpy(&bits, &value, sizeof bits);
                hash = (hash ^ bits) * 0xff51afd7ed558ccdULL;
                hash ^= hash >> 33;
            }
            for (size_t i = hash & (capacity - 1);; i = (i + 1) & (capacity - 1)) {
                if (table[i] == kNone) {
                    table[i] = static_cast<uint32_t>(v);
                    break;
                }
                if (same_point(at(table[i]), &pos_[3 * v])) {
                    pairs.emplace_back(table[i], static_cast<uint32_t>(v));
                    break;
                }
            }
        }
    }

    // Parts vertices u and w, which share a position.
    bool part(uint32_t u, uint32_t w) {
        uint32_t edge = kNone;  // the corner at u of an edge to w, which has no length
        fk_.clear();
        if (walk(corner_of_[u], &fk_, kMaxFan))
            for (uint32_t corner : fk_)
                if (tri_[next3(corner)] == w) edge = corner;
        if (edge != kNone && collapse(edge, false, true)) return true;  // w merges into u
        return relocate(w, false) || relocate(u, false) || nudge(w) || nudge(u);
    }

    void separate() {
        std::vector<std::pair<uint32_t, uint32_t>> pairs;
        for (int pass = 0; pass < kSeparatePasses; ++pass) {
            coincident(pairs);
            if (pairs.empty()) break;
            bool progress = false;
            for (const auto &pair : pairs)
                if (corner_of_[pair.first] != kNone && corner_of_[pair.second] != kNone &&
                    same_point(at(pair.first), at(pair.second)) && part(pair.first, pair.second))
                    progress = true;
            if (!progress) break;
        }
        coincident(pairs);
        report_.coincident = pairs.size();
    }

    // ------------------------------------------------------------ results

    // Measures the interior normals of the triangles changed since the last
    // call, or (`last`) of every changed triangle that remains, with the
    // largest estimated deviation among them.
    void measure(bool last = false) {
        std::vector<uint32_t> which;
        for (size_t t = 0; t < nt_; ++t)
            if ((last ? touched_[t] != 0 : touched_[t] == 1) && alive(t)) which.push_back(static_cast<uint32_t>(t));
        if (which.empty()) return;
        // A local copy: the triangles and the vertices they use.
        std::vector<uint32_t> local(nv_, kNone), triangles(3 * which.size()), all(which.size());
        std::vector<double> points;
        for (size_t i = 0; i < which.size(); ++i)
            for (int k = 0; k < 3; ++k) {
                const uint32_t v = tri_[3 * size_t(which[i]) + k];
                if (local[v] == kNone) {
                    local[v] = static_cast<uint32_t>(points.size() / 3);
                    points.insert(points.end(), at(v), at(v) + 3);
                }
                triangles[3 * i + k] = local[v];
            }
        std::iota(all.begin(), all.end(), 0u);
        const std::vector<double> values = field_values(field_, s_.threads, s_.spatial_order, points);
        std::vector<double> slopes;
        gradients(field_, points.size() / 3, s_.gradient_step, s_.threads, s_.spatial_order,
                  [&](size_t v, double *p) { std::copy_n(&points[3 * v], 3, p); }, &slopes);
        std::vector<TriangleResult> results(which.size());
        measure_triangles(field_, s_.threads, s_.spatial_order, s_.gradient_step, points.data(), triangles.data(),
                          values.data(), slopes.data(), all, results);
        for (size_t i = 0; i < which.size(); ++i) {
            std::copy_n(results[i].normal, 3, &ref_[3 * size_t(which[i])]);
            if (last) report_.max_deviation = std::fmax(report_.max_deviation, results[i].deviation);
            touched_[which[i]] = 2;
        }
    }

    // Final measurements, then the surface without the removed triangles and
    // the vertices they leave unused.
    void finish() {
        measure(true);
        for (size_t t = 0; t < nt_; ++t) report_.folded += alive(t) && shape_of(t).bad();
        if (m_.vertex_normals.size() == 3 * nv_) {
            std::vector<uint32_t> which;
            for (size_t v = 0; v < nv_; ++v)
                if (moved_[v] && corner_of_[v] != kNone) which.push_back(static_cast<uint32_t>(v));
            if (!which.empty()) {
                const std::vector<double> normals =
                    gradients(field_, which.size(), s_.gradient_step, s_.threads, s_.spatial_order,
                              [&](size_t i, double *p) { std::copy_n(at(which[i]), 3, p); });
                for (size_t i = 0; i < which.size(); ++i)
                    std::copy_n(&normals[3 * i], 3, &m_.vertex_normals[3 * size_t(which[i])]);
            }
        }
        if (!report_.removed) {
            m_.interior_normals = std::move(ref_);
            return;
        }
        const bool marks = m_.marks.size() == nv_, normals = m_.vertex_normals.size() == 3 * nv_;
        std::vector<uint32_t> index(nv_, kNone);
        for (uint32_t v : tri_)
            if (v != kNone) index[v] = 0;
        size_t vertices = 0;
        for (size_t v = 0; v < nv_; ++v) {
            if (index[v] == kNone) continue;
            index[v] = static_cast<uint32_t>(vertices);
            std::copy_n(&pos_[3 * v], 3, &pos_[3 * vertices]);
            if (normals) std::copy_n(&m_.vertex_normals[3 * v], 3, &m_.vertex_normals[3 * vertices]);
            if (marks) m_.marks[vertices] = m_.marks[v];
            ++vertices;
        }
        pos_.resize(3 * vertices);
        if (normals) m_.vertex_normals.resize(3 * vertices);
        if (marks) m_.marks.resize(vertices);
        size_t triangles = 0;
        for (size_t t = 0; t < nt_; ++t) {
            if (!alive(t)) continue;
            for (int k = 0; k < 3; ++k) {
                tri_[3 * triangles + k] = index[tri_[3 * t + k]];
                ref_[3 * triangles + k] = ref_[3 * t + k];
            }
            ++triangles;
        }
        tri_.resize(3 * triangles);
        ref_.resize(3 * triangles);
        m_.interior_normals = std::move(ref_);
    }

    const MeshField &field_;
    const RepairSettings &s_;
    Surface &m_;
    std::vector<double> &pos_;
    std::vector<uint32_t> &tri_;
    const size_t nv_, nt_;
    std::vector<double> ref_;          // 3 per triangle: the unit field normal at its centroid (zero: none)
    std::vector<uint32_t> opp_;        // per corner: the corner across the opposite edge
    std::vector<uint32_t> corner_of_;  // per vertex: a corner at it (kNone: unused)
    std::vector<uint8_t> touched_;     // per triangle: changed since it was measured (1), or before (2)
    std::vector<uint8_t> moved_;       // per vertex
    std::vector<uint32_t> fd_, fk_;    // fans of an operation
    std::vector<double> old_points_, new_points_, x_, y_, z_, f_;
    RepairReport report_;
};

}  // namespace

RepairReport repair_surface(const MeshField &field, const RepairSettings &settings, Surface &surface) {
    return Repairer(field, settings, surface).run();
}

}  // namespace rsdf
