// Finishing a closed surface as a solid for other software (3MF export).
//
// A reader of an exported mesh shares vertices by position (some within a
// tolerance, some after rounding them to a grid) and takes every shell for a
// body, so the surface must not hold what a mesh that is closed by its
// indices may:
// - Specks: shells thinner than the tolerance, which the field forms where
//   two surfaces all but coincide. A shell (but the largest) whose mean
//   half thickness, 3 |volume| / area (a ball's radius, a cube's half side),
//   is within the tolerance is dropped, before the steps below and again
//   after them (they may thin a small shell to one, or cut one off).
// - Folds and thin triangles: triangles facing against the field normal at
//   their centroid, which dual contouring leaves where a leaf's vertex falls
//   back to its box, and triangles lower than the spacing (so no edge is
//   shorter). An edge of such a triangle collapses or flips, or one of its
//   vertices moves toward the centre of its neighbours and back onto the
//   surface, when that leaves fewer such triangles there, makes no other
//   one and keeps the changed triangles as close to the surface as the
//   tolerance, or as they were.
// - Crossings: triangles an edge of another passes through, found with a
//   tree of the triangles' boxes. What the steps above leave of these and of
//   folds is cut out with one or a few of its vertices, and the hole is
//   triangulated again (the triangulation of its border with the fewest
//   triangles against the field, then the shortest edges, that joins no two
//   vertices an edge outside already joins), when that leaves fewer
//   defective triangles, none thin, none crossing another and all as close
//   to the surface as the tolerance, or as the triangles cut out were.
// - Close vertices: extraction separates sheets that touch by copying their
//   vertex, and thin features bring others within the spacing. One joined
//   to the other by an edge merges into it; any other moves away, so
//   sharing vertices by position does not join the sheets again.
// Operations run one at a time in index order; only measurements and
// searches run on the threads, so nothing depends on their count. Every
// operation keeps the triangles it changes clear of all others, so the
// crossings found at the start only go. A changed triangle is judged against
// the field normal it had; each pass ends by measuring the normals where the
// triangles now lie, and the next takes up what that shows. What no
// operation improves stays, and the report counts it.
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
constexpr int kMendPasses = 4;
constexpr int kSeparatePasses = 4;
constexpr double kDegenerate = 1e-12;   // doubled area over summed squared sides of a triangle with no normal
constexpr double kSliver = 1e-3;        // a changed triangle of lower quality must not get worse
constexpr double kSteps[] = {1.0, 0.5, 0.25};  // parts of the way to the centre of its neighbours a vertex moves
constexpr int kNudges = 8;              // lengths (each an eighth of the last) the last resort step apart tries
constexpr size_t kLeaf = 8;             // triangles in a leaf of the tree
constexpr size_t kMaxLoop = 24;         // vertices around a hole to triangulate again
constexpr size_t kMaxLoops = 4;         // holes one cut may leave
constexpr size_t kMaxBorder = 48;       // edges around one cut
constexpr size_t kMaxSet = 8;           // vertices cut out at once
constexpr size_t kMaxPartners = 4;      // crossing triangles whose vertices a cut may take
constexpr double kFilter = 1e-11;       // a signed volume below this share of its edges' product has no certain sign
constexpr double kApart = 1.0625;       // spacings between two vertices pushed apart
constexpr size_t kRefillShare = 64;     // triangles per cut that may fail to refill (at least kRefillFloor fail)
constexpr size_t kRefillFloor = 8192;   // before cutting stops: a mesh full of defects is not one to mend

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
    double height;    // its shortest altitude
    bool degenerate;  // no normal
};

Shape shape(const double *a, const double *b, const double *c, const double *reference) {
    double n[3];
    facet(a, b, c, n);
    const double length = std::sqrt(dot3(n, n));
    const double ab = distance2(a, b), bc = distance2(b, c), ca = distance2(c, a), sides = ab + bc + ca;
    Shape out{1.0, 0.0, 0.0, !(length > kDegenerate * sides)};
    if (out.degenerate) return out;
    out.quality = 3.4641016151377544 * length / sides;
    out.height = length / std::sqrt(std::fmax(ab, std::fmax(bc, ca)));
    if (dot3(reference, reference) > 0) out.facing = dot3(n, reference) / length;
    return out;
}

// The sign of the volume of tetrahedron a, b, c, d (positive when d is on the
// side of abc that its counter-clockwise normal faces), or 0 where rounding
// could change it. Positions are single-precision values, so the edge
// vectors are exact but for ends of very different magnitude, far within
// the filter.
int side(const double *a, const double *b, const double *c, const double *d) {
    const double u[3] = {b[0] - a[0], b[1] - a[1], b[2] - a[2]}, v[3] = {c[0] - a[0], c[1] - a[1], c[2] - a[2]},
                 w[3] = {d[0] - a[0], d[1] - a[1], d[2] - a[2]};
    const double value = u[0] * (v[1] * w[2] - v[2] * w[1]) + u[1] * (v[2] * w[0] - v[0] * w[2]) +
                         u[2] * (v[0] * w[1] - v[1] * w[0]);
    return std::fabs(value) > kFilter * std::sqrt(dot3(u, u) * dot3(v, v) * dot3(w, w)) ? (value > 0 ? 1 : -1) : 0;
}

// Whether two triangles (vertex indices, corner positions) cross: an edge of
// one passes through the interior of the other. Triangles that share an
// edge do not, and an edge from a vertex they share is not tried.
bool crossing(const uint32_t *ia, const double *const *a, const uint32_t *ib, const double *const *b) {
    int shared = 0;
    for (int i = 0; i < 3; ++i)
        for (int j = 0; j < 3; ++j) shared += ia[i] == ib[j];
    if (shared >= 2) return false;
    for (int pass = 0; pass < 2; ++pass) {
        const uint32_t *ie = pass ? ib : ia, *it = pass ? ia : ib;
        const double *const *e = pass ? b : a, *const *t = pass ? a : b;
        int sides[3];  // 2: a vertex of the other triangle
        for (int k = 0; k < 3; ++k)
            sides[k] = ie[k] == it[0] || ie[k] == it[1] || ie[k] == it[2] ? 2 : side(t[0], t[1], t[2], e[k]);
        for (int k = 0; k < 3; ++k) {
            const int n = k == 2 ? 0 : k + 1;
            if (sides[k] == 2 || sides[n] == 2 || sides[k] * sides[n] >= 0) continue;
            const int s0 = side(e[k], e[n], t[0], t[1]), s1 = side(e[k], e[n], t[1], t[2]),
                      s2 = side(e[k], e[n], t[2], t[0]);
            if (s0 != 0 && s0 == s1 && s1 == s2) return true;
        }
    }
    return false;
}

// A box of single-precision bounds.
struct Box {
    float lo[3], hi[3];

    Box() : lo{INFINITY, INFINITY, INFINITY}, hi{-INFINITY, -INFINITY, -INFINITY} {}
    void add(const double *p) {
        for (int k = 0; k < 3; ++k) {
            lo[k] = std::fmin(lo[k], static_cast<float>(p[k]));
            hi[k] = std::fmax(hi[k], static_cast<float>(p[k]));
        }
    }
    void add(const Box &box) {
        for (int k = 0; k < 3; ++k) {
            lo[k] = std::fmin(lo[k], box.lo[k]);
            hi[k] = std::fmax(hi[k], box.hi[k]);
        }
    }
    bool meets(const Box &box) const {
        return lo[0] <= box.hi[0] && box.lo[0] <= hi[0] && lo[1] <= box.hi[1] && box.lo[1] <= hi[1] &&
               lo[2] <= box.hi[2] && box.lo[2] <= hi[2];
    }
};

// A triangle an operation would make.
struct Draft {
    uint32_t v[3];
    double p[9];
};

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
        build_tree();
        find_crossings();
        untangle();
        mend();
        separate();
        if (cuts_ || shells_ > 1) drop_specks();  // a cut neck may leave one, a shell may have thinned to one
        finish();
        return report_;
    }

private:
    // A triangle of loop vertices i < k < j that may fill a hole, with its summed squared sides.
    struct Candidate {
        uint8_t i, k, j;
        double weight;
    };

    // One that does: its loop, and the field normal at its centroid.
    struct Fill {
        uint8_t loop, i, k, j;
        double normal[3];
    };

    const double *at(uint32_t v) const { return &pos_[3 * size_t(v)]; }
    bool alive(size_t t) const { return tri_[3 * t] != kNone; }
    bool sharp(uint32_t v) const { return m_.marks.size() == nv_ && (m_.marks[v] & kSharpVertex); }

    Shape shape_of(size_t t) const {
        return shape(at(tri_[3 * t]), at(tri_[3 * t + 1]), at(tri_[3 * t + 2]), &ref_[3 * t]);
    }

    // Without a normal, against the field or lower than the spacing.
    bool bad(const Shape &s) const { return s.degenerate || s.facing < 0 || s.height < s_.spacing; }

    // Bad, or crossing another triangle.
    bool defective(size_t t) const { return bad(shape_of(t)) || crossed(static_cast<uint32_t>(t)); }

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

    // Drops every shell but the largest whose mean half thickness is within the tolerance.
    void drop_specks() {
        std::vector<uint32_t> parent(nv_);
        std::iota(parent.begin(), parent.end(), 0u);
        auto root = [&](uint32_t v) {
            while (parent[v] != v) v = parent[v] = parent[parent[v]];
            return v;
        };
        for (size_t t = 0; t < nt_; ++t)
            for (int k = 0; k < 2 && alive(t); ++k) {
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
            if (!alive(t)) continue;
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
        size_t found = 0;
        shells_ = 0;
        for (uint32_t s = 0; s < shells; ++s) {
            if (origin[s] == kNone) continue;
            if (s != largest && 3 * std::fabs(volume[s]) <= s_.tolerance * area[s]) {
                speck[s] = 1;
                ++found;
            } else {
                ++shells_;
            }
        }
        if (!found) return;
        report_.specks += found;
        // A speck goes whole, with its vertices and (once the tree exists) its crossings.
        for (size_t t = 0; t < nt_; ++t)
            if (alive(t) && speck[shell[root(tri_[3 * t])]]) {
                for (int k = 0; k < 3 && !corner_of_.empty(); ++k) corner_of_[tri_[3 * t + k]] = kNone;
                tri_[3 * t] = tri_[3 * t + 1] = tri_[3 * t + 2] = kNone;
                ++report_.removed;
                changed(static_cast<uint32_t>(t));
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
        // Vertices whose triangles are not one fan of at most kMaxFan stay as they are.
        pinned_.assign(nv_, 0);
        parallel_chunks(chunks_of(nv_, kChunk), s_.threads, [&](size_t chunk) {
            const size_t end = std::min(nv_, (chunk + 1) * kChunk);
            for (size_t v = chunk * kChunk; v < end; ++v)
                pinned_[v] = first[v] < first[v + 1] && walk(corner_of_[v], nullptr, kMaxFan) != first[v + 1] - first[v];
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
    bool close_enough() { return largest_value(new_points_) <= allowance(old_points_); }

    // How far from the surface triangles may come to lie that replace those
    // sampled at `points`: the tolerance, or as far as they were (where the
    // field has a value there).
    double allowance(const std::vector<double> &points) {
        const double were = largest_value(points);
        return std::isfinite(were) ? std::fmax(s_.tolerance, were) : s_.tolerance;
    }

    // ------------------------------------------------------------ operations

    // Collapses the edge (tri[c], tri[next3(c)]): drop merges into keep,
    // which stays. `zero`: the two share a position, so no triangle changes
    // shape. Otherwise the collapse must leave fewer bad triangles around
    // drop and no good one bad, and stay close to the surface. A changed
    // triangle is judged against the field normal it had (measure() takes
    // the normal where it lies now once the pass is over).
    bool collapse(uint32_t c, bool drop_first, bool zero) {
        const uint32_t a = tri_[c], b = tri_[next3(c)];
        const uint32_t drop = drop_first ? a : b, keep = drop_first ? b : a;
        const uint32_t cx = prev3(c), oc = opp_[cx];
        if (oc == kNone || pinned_[drop] || pinned_[keep]) return false;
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
                before += bad(was);
                add_centroid(at(drop), w1, w2, old_points_);
                if (t == ta || t == tb) continue;
                const Shape now = shape(pk, w1, w2, &ref_[3 * size_t(t)]);
                if (now.degenerate || (bad(now) && !bad(was))) return false;
                if (now.quality < kSliver && now.quality < was.quality) return false;
                after += bad(now);
                add_centroid(pk, w1, w2, new_points_);
                for (int k = 0; k < 3; ++k) new_points_.push_back(0.5 * (pk[k] + w1[k]));  // its edge from keep
            }
            if (after >= before || !close_enough()) return false;
        }
        if (tree_ready_) {
            stamp();
            drafts_.clear();
            for (size_t i = 0; i < nd; ++i) {
                const uint32_t corner = fd_[i], t = corner / 3;
                stamp_[t] = stamp_now_;
                if (t == ta || t == tb) continue;
                drafts_.push_back(draft(keep, tri_[next3(corner)], tri_[prev3(corner)], pk));
            }
            if (!clear()) return false;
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
            changed(t);
        }
        for (uint32_t t : {ta, tb}) {
            tri_[3 * t] = tri_[3 * t + 1] = tri_[3 * t + 2] = kNone;
            changed(t);
        }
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
        const int before = bad(shape_of(t)) + bad(shape_of(u));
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
        if (bad(one) || bad(two) || !before) return false;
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
        if (tree_ready_) {
            stamp();
            stamp_[t] = stamp_[u] = stamp_now_;
            drafts_.assign({draft(a, b, d, pa), draft(d, e, a, pd)});
            if (!clear()) return false;
        }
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
        changed(t);
        changed(u);
        ++report_.flipped;
        return true;
    }

    // Moves vertex v to p when that keeps its triangles sound: none without
    // a normal, none bad that was not (against the field normal it had), no
    // sliver made worse, at most `allowed` bad ones, and (`measured`) all as
    // close to the surface as the tolerance or as they were. fk_ holds v's
    // fan.
    bool place(uint32_t v, const double *p, int allowed, bool measured) {
        const double *pv = at(v);
        if (pinned_[v] || same_point(p, pv)) return false;
        int after = 0;
        old_points_.assign(pv, pv + 3);
        new_points_.assign(p, p + 3);
        for (uint32_t corner : fk_) {
            const double *w1 = at(tri_[next3(corner)]), *w2 = at(tri_[prev3(corner)]);
            const Shape was = shape_of(corner / 3), now = shape(p, w1, w2, &ref_[3 * size_t(corner / 3)]);
            if (now.degenerate || (bad(now) && !bad(was))) return false;
            if (now.quality < kSliver && now.quality < was.quality) return false;
            after += bad(now);
            add_centroid(pv, w1, w2, old_points_);
            add_centroid(p, w1, w2, new_points_);
        }
        if (after > allowed || (measured && !close_enough())) return false;
        if (tree_ready_) {
            stamp();
            drafts_.clear();
            for (uint32_t corner : fk_) {
                stamp_[corner / 3] = stamp_now_;
                drafts_.push_back(draft(v, tri_[next3(corner)], tri_[prev3(corner)], p));
            }
            if (!clear()) return false;
        }
        std::copy(p, p + 3, &pos_[3 * size_t(v)]);
        for (uint32_t corner : fk_) {
            touched_[corner / 3] = 1;
            changed(corner / 3);
        }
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
            before += bad(shape_of(corner / 3));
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
            before += bad(shape_of(corner / 3));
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
        std::vector<uint32_t> todo;
        for (int pass = 0; pass < kUntanglePasses; ++pass) {
            todo.clear();
            for (size_t t = 0; t < nt_; ++t)
                if (alive(t) && bad(shape_of(t))) todo.push_back(static_cast<uint32_t>(t));
            if (todo.empty()) break;
            bool progress = false;
            for (uint32_t t : todo)
                if (alive(t) && bad(shape_of(t)) && fix(t)) progress = true;
            if (!progress) break;
            measure();
        }
    }

    // ------------------------------------------------------------ crossings

    Box box_of(size_t t) const {
        Box box;
        for (int k = 0; k < 3; ++k) box.add(at(tri_[3 * t + k]));
        return box;
    }

    Draft draft(uint32_t moved, uint32_t second, uint32_t third, const double *p) const {
        Draft out{{moved, second, third}, {}};
        std::copy_n(p, 3, out.p);
        std::copy_n(at(second), 3, out.p + 3);
        std::copy_n(at(third), 3, out.p + 6);
        return out;
    }

    // The tree: the triangles in Morton order of their centroids, kLeaf to a
    // leaf, under a complete binary tree of boxes (node k's children are 2k
    // and 2k + 1; the leaves follow the inner nodes). A triangle keeps its
    // leaf whatever an operation makes of it; the boxes above only grow.
    void build_tree() {
        std::vector<uint32_t> live;
        for (size_t t = 0; t < nt_; ++t)
            if (alive(t)) live.push_back(static_cast<uint32_t>(t));
        if (live.empty()) return;
        const std::vector<uint32_t> order =
            morton_order(live.size(), s_.threads, [&](size_t i, double *p) { centroid(live[i], p); });
        slots_.resize(live.size());
        place_.assign(nt_, kNone);
        for (size_t i = 0; i < live.size(); ++i) {
            slots_[i] = live[order[i]];
            place_[slots_[i]] = static_cast<uint32_t>(i);
        }
        leaves_ = chunks_of(slots_.size(), kLeaf);
        first_leaf_ = 1;
        while (first_leaf_ < leaves_) first_leaf_ *= 2;
        boxes_.assign(2 * first_leaf_, Box());
        parallel_chunks(chunks_of(leaves_, kChunk), s_.threads, [&](size_t chunk) {
            const size_t last = std::min(leaves_, (chunk + 1) * kChunk);
            for (size_t leaf = chunk * kChunk; leaf < last; ++leaf) {
                const size_t stop = std::min(slots_.size(), (leaf + 1) * kLeaf);
                for (size_t i = leaf * kLeaf; i < stop; ++i) boxes_[first_leaf_ + leaf].add(box_of(slots_[i]));
            }
        });
        for (size_t k = first_leaf_ - 1; k >= 1; --k) {
            boxes_[k] = boxes_[2 * k];
            boxes_[k].add(boxes_[2 * k + 1]);
        }
        stamp_.assign(nt_, 0);
        tree_ready_ = true;
    }

    // Visits the triangles of the leaves whose boxes meet `box`, until
    // visit(triangle) returns false.
    template <class Visit>
    void near(const Box &box, const Visit &visit) const {
        size_t stack[64];
        int top = 0;
        stack[top++] = 1;
        while (top) {
            const size_t k = stack[--top];
            if (!boxes_[k].meets(box)) continue;
            if (k < first_leaf_) {
                stack[top++] = 2 * k;
                stack[top++] = 2 * k + 1;
                continue;
            }
            const size_t leaf = k - first_leaf_, stop = std::min(slots_.size(), (leaf + 1) * kLeaf);
            for (size_t i = leaf * kLeaf; i < stop; ++i)
                if (!visit(slots_[i])) return;
        }
    }

    // Triangle t changed or went: the boxes above it hold what it is now,
    // and the crossings it had are no more (an operation leaves none).
    void changed(uint32_t t) {
        if (!tree_ready_) return;
        if (alive(t)) {
            const Box box = box_of(t);
            for (size_t k = first_leaf_ + place_[t] / kLeaf; k >= 1; k /= 2) boxes_[k].add(box);
        }
        for (auto use = uses_of(t); use != uses_.end() && use->first == t; ++use) pair_gone_[use->second] = 1;
    }

    std::vector<std::pair<uint32_t, uint32_t>>::const_iterator uses_of(uint32_t t) const {
        return std::lower_bound(uses_.begin(), uses_.end(), std::make_pair(t, uint32_t(0)));
    }

    // Whether triangle t crosses another, as far as find_crossings found.
    bool crossed(uint32_t t) const {
        for (auto use = uses_of(t); use != uses_.end() && use->first == t; ++use)
            if (!pair_gone_[use->second]) return true;
        return false;
    }

    bool crosses(uint32_t t, uint32_t u) const {
        const double *a[3] = {at(tri_[3 * size_t(t)]), at(tri_[3 * size_t(t) + 1]), at(tri_[3 * size_t(t) + 2])};
        const double *b[3] = {at(tri_[3 * size_t(u)]), at(tri_[3 * size_t(u) + 1]), at(tri_[3 * size_t(u) + 2])};
        return crossing(&tri_[3 * size_t(t)], a, &tri_[3 * size_t(u)], b);
    }

    // Every pair of triangles that cross, in tree order.
    void find_crossings() {
        if (!tree_ready_) return;
        std::vector<std::vector<std::pair<uint32_t, uint32_t>>> found(chunks_of(leaves_, kChunk));
        parallel_chunks(found.size(), s_.threads, [&](size_t chunk) {
            const size_t stop = std::min(slots_.size(), (chunk + 1) * kChunk * kLeaf);
            for (size_t i = chunk * kChunk * kLeaf; i < stop; ++i) {
                const uint32_t t = slots_[i];
                near(box_of(t), [&](uint32_t u) {
                    if (place_[u] > i && crosses(t, u)) found[chunk].emplace_back(t, u);
                    return true;
                });
            }
        });
        for (const auto &part : found) pairs_.insert(pairs_.end(), part.begin(), part.end());
        if (pairs_.size() >= UINT32_MAX) throw Error("the mesh crosses itself too often to repair");
        pair_gone_.assign(pairs_.size(), 0);
        uses_.reserve(2 * pairs_.size());
        for (size_t i = 0; i < pairs_.size(); ++i) {
            uses_.emplace_back(pairs_[i].first, static_cast<uint32_t>(i));
            uses_.emplace_back(pairs_[i].second, static_cast<uint32_t>(i));
        }
        std::sort(uses_.begin(), uses_.end());
    }

    // A new stamp for the triangles an operation changes, and a new mark for
    // the vertices around one of a hole's; neither ever means an old one.
    void stamp() {
        if (++stamp_now_ == 0) {
            std::fill(stamp_.begin(), stamp_.end(), 0u);
            stamp_now_ = 1;
        }
    }

    void mark() {
        if (++mark_now_ == 0) {
            std::fill(mark_.begin(), mark_.end(), 0u);
            mark_now_ = 1;
        }
    }

    // Whether no draft crosses another draft or a triangle that stays (one
    // without the current stamp).
    bool clear() const {
        for (size_t i = 0; i < drafts_.size(); ++i) {
            const Draft &d = drafts_[i];
            const double *a[3] = {d.p, d.p + 3, d.p + 6};
            Box box;
            for (const double *p : a) box.add(p);
            for (size_t j = 0; j < i; ++j) {
                const double *b[3] = {drafts_[j].p, drafts_[j].p + 3, drafts_[j].p + 6};
                if (crossing(d.v, a, drafts_[j].v, b)) return false;
            }
            bool free = true;
            near(box, [&](uint32_t u) {
                if (!alive(u) || stamp_[u] == stamp_now_) return true;
                const double *b[3] = {at(tri_[3 * size_t(u)]), at(tri_[3 * size_t(u) + 1]), at(tri_[3 * size_t(u) + 2])};
                free = !crossing(d.v, a, &tri_[3 * size_t(u)], b);
                return free;
            });
            if (!free) return false;
        }
        return true;
    }

    // ------------------------------------------------------------ holes

    void values_at(const std::vector<double> &points, std::vector<double> &out) {
        const size_t count = points.size() / 3;
        x_.resize(count);
        y_.resize(count);
        z_.resize(count);
        out.resize(count);
        for (size_t i = 0; i < count; ++i) {
            x_[i] = points[3 * i];
            y_[i] = points[3 * i + 1];
            z_[i] = points[3 * i + 2];
        }
        field_.evaluate(static_cast<int>(count), x_.data(), y_.data(), z_.data(), out.data());
    }

    // Unit field normals at points (zero where the gradient vanishes).
    void normals_at(const std::vector<double> &points, std::vector<double> &out) {
        constexpr size_t kPoints = kBatch / 4;
        const size_t count = points.size() / 3;
        out.resize(3 * count);
        const BatchField batch = field_.batch();
        double x[kPoints], y[kPoints], z[kPoints], nx[kPoints], ny[kPoints], nz[kPoints];
        for (size_t first = 0; first < count; first += kPoints) {
            const size_t n = std::min(kPoints, count - first);
            for (size_t i = 0; i < n; ++i) {
                x[i] = points[3 * (first + i)];
                y[i] = points[3 * (first + i) + 1];
                z[i] = points[3 * (first + i) + 2];
            }
            batch_gradients(batch, static_cast<int>(n), x, y, z, s_.gradient_step, nx, ny, nz);
            for (size_t i = 0; i < n; ++i) {
                out[3 * (first + i)] = nx[i];
                out[3 * (first + i) + 1] = ny[i];
                out[3 * (first + i) + 2] = nz[i];
            }
        }
    }

    // Whether draft d crosses a triangle that stays (one without the current stamp).
    bool crosses_outside(const Draft &d) const {
        const double *a[3] = {d.p, d.p + 3, d.p + 6};
        Box box;
        for (const double *p : a) box.add(p);
        bool free = true;
        near(box, [&](uint32_t u) {
            if (!alive(u) || stamp_[u] == stamp_now_) return true;
            const double *b[3] = {at(tri_[3 * size_t(u)]), at(tri_[3 * size_t(u) + 1]), at(tri_[3 * size_t(u) + 2])};
            free = !crossing(d.v, a, &tri_[3 * size_t(u)], b);
            return free;
        });
        return !free;
    }

    // The triangulation of the loop of n vertices (with the corner across
    // each of its edges in the triangle that stays there) that joins no two
    // of them an edge outside the cut joins, has no bad triangle, none
    // crossing a triangle that stays and none farther from the surface than
    // `limit` (at its centroid and its new sides' midpoints), and of those
    // the fewest triangles against the field, then the least summed squared
    // sides. Appends its triangles to fills_ and drafts_ and returns how
    // many face against the field, or -1 when there is none.
    int triangulate(uint8_t which, const uint32_t *loop, const uint32_t *across, size_t n, double limit) {
        if (n == 3 && across[0] / 3 == across[1] / 3) return -1;  // the cut is all that covers a triangle's back
        // Chords: pairs of loop vertices a triangle may join (1), border edges (2), others (0).
        uint8_t chord[kMaxLoop][kMaxLoop] = {};
        for (size_t i = 0; i < n; ++i) {
            mark();
            fan_.clear();
            if (!walk(corner_at(across[i] / 3, loop[i]), &fan_, kMaxFan)) return -1;
            for (uint32_t corner : fan_)
                if (stamp_[corner / 3] != stamp_now_) mark_[tri_[next3(corner)]] = mark_[tri_[prev3(corner)]] = mark_now_;
            for (size_t j = i + 1; j < n; ++j)
                chord[i][j] = j == i + 1 || (i == 0 && j == n - 1) ? 2 : mark_[loop[j]] != mark_now_;
        }
        points_.clear();
        for (size_t i = 0; i < n; ++i)
            for (size_t j = i + 1; j < n; ++j)
                if (chord[i][j] == 1)
                    for (int k = 0; k < 3; ++k) points_.push_back(0.5 * (at(loop[i])[k] + at(loop[j])[k]));
        values_at(points_, values_);
        size_t sample = 0;
        for (size_t i = 0; i < n; ++i)
            for (size_t j = i + 1; j < n; ++j)
                if (chord[i][j] == 1 && !(std::fabs(values_[sample++]) <= limit)) chord[i][j] = 0;
        // Candidates: triangles of loop vertices i < k < j with allowed sides and a sound shape.
        std::vector<Candidate> &candidates = candidates_;
        candidates.clear();
        points_.clear();
        const double zero[3] = {0, 0, 0};
        for (size_t i = 0; i < n; ++i)
            for (size_t k = i + 1; k < n; ++k)
                for (size_t j = k + 1; j < n; ++j) {
                    if (!chord[i][k] || !chord[k][j] || !chord[i][j]) continue;
                    const double *a = at(loop[i]), *b = at(loop[k]), *c = at(loop[j]);
                    const Shape s = shape(a, b, c, zero);
                    if (s.degenerate || s.height < s_.spacing || s.quality < kSliver) continue;
                    candidates.push_back({static_cast<uint8_t>(i), static_cast<uint8_t>(k), static_cast<uint8_t>(j),
                                          distance2(a, b) + distance2(b, c) + distance2(c, a)});
                    add_centroid(a, b, c, points_);
                }
        if (candidates.empty()) return -1;
        values_at(points_, values_);
        normals_at(points_, normals_);
        // The best triangulation of every stretch i..j of the loop closed by chord (i, j).
        struct Best {
            int against;  // -1: none
            double weight;
            uint32_t candidate;
        };
        Best best[kMaxLoop][kMaxLoop];
        for (size_t i = 0; i < n; ++i)
            for (size_t j = 0; j < n; ++j) best[i][j] = {j == i + 1 ? 0 : -1, 0.0, kNone};
        // Candidates come ordered by i, then k, then j; stretches are solved shortest first.
        std::vector<uint32_t> &sorted = sorted_;
        sorted.resize(candidates.size());
        std::iota(sorted.begin(), sorted.end(), 0u);
        std::stable_sort(sorted.begin(), sorted.end(), [&](uint32_t p, uint32_t q) {
            return candidates[p].j - candidates[p].i < candidates[q].j - candidates[q].i;
        });
        const auto drafted = [&](const Candidate &c) {
            Draft d{{loop[c.i], loop[c.k], loop[c.j]}, {}};
            for (int k = 0; k < 3; ++k) std::copy_n(at(d.v[k]), 3, d.p + 3 * k);
            return d;
        };
        for (uint32_t index : sorted) {
            const Candidate &c = candidates[index];
            if (!(std::fabs(values_[index]) <= limit)) continue;
            const Best &left = best[c.i][c.k], &right = best[c.k][c.j];
            if (left.against < 0 || right.against < 0 || crosses_outside(drafted(c))) continue;
            const Shape s = shape(at(loop[c.i]), at(loop[c.k]), at(loop[c.j]), &normals_[3 * size_t(index)]);
            const int against = left.against + right.against + (s.facing < 0);
            const double weight = left.weight + right.weight + c.weight;
            Best &here = best[c.i][c.j];
            if (here.against < 0 || against < here.against || (against == here.against && weight < here.weight))
                here = {against, weight, index};
        }
        const Best &whole = best[0][n - 1];
        if (whole.against < 0) return -1;
        uint32_t stack[kMaxLoop];
        size_t top = 0;
        stack[top++] = whole.candidate;
        while (top) {
            const uint32_t index = stack[--top];
            const Candidate &c = candidates[index];
            Fill fill{which, c.i, c.k, c.j, {}};
            std::copy_n(&normals_[3 * size_t(index)], 3, fill.normal);
            fills_.push_back(fill);
            drafts_.push_back(drafted(c));
            if (c.k > c.i + 1) stack[top++] = best[c.i][c.k].candidate;
            if (c.j > c.k + 1) stack[top++] = best[c.k][c.j].candidate;
        }
        return whole.against;
    }

    // Cuts out the triangles around the `count` vertices of `set` and
    // triangulates the holes again (triangulate), when that leaves fewer
    // triangles against the field than the cut held defective ones, none of
    // the new triangles crosses another and all lie as close to the surface
    // as the tolerance or as the cut did. The cut's border is one loop, or
    // several where the cut wraps a neck, which the new triangles then close
    // on either side; no loop may pass a vertex twice or exceed kMaxLoop
    // vertices, and no two may join the same two vertices. Cuts that fail
    // cost as much as those that succeed, so once a share of the mesh's
    // size has failed no more are tried.
    bool refill(const uint32_t *set, size_t count) {
        if (!tree_ready_ || failed_ > std::max(kRefillFloor, nt_ / kRefillShare)) return false;
        const bool done = refilled(set, count);
        failed_ += !done;
        return done;
    }

    bool refilled(const uint32_t *set, size_t count) {
        stamp();
        region_.clear();
        for (size_t i = 0; i < count; ++i) {
            if (corner_of_[set[i]] == kNone || pinned_[set[i]]) return false;
            fan_.clear();
            if (!walk(corner_of_[set[i]], &fan_, kMaxFan)) return false;
            for (uint32_t corner : fan_) {
                if (pinned_[tri_[next3(corner)]]) return false;  // every vertex of the cut has one fan
                if (stamp_[corner / 3] != stamp_now_) {
                    stamp_[corner / 3] = stamp_now_;
                    region_.push_back(corner / 3);
                }
            }
        }
        // The border: the cut's corners across an edge whose other triangle stays.
        uint32_t border[kMaxBorder];
        size_t edges = 0;
        for (uint32_t t : region_)
            for (uint32_t c = 3 * t; c < 3 * t + 3; ++c) {
                const uint32_t o = opp_[c];
                if (o == kNone) return false;
                if (stamp_[o / 3] == stamp_now_) continue;
                if (edges == kMaxBorder) return false;
                border[edges++] = c;
            }
        if (edges < 3) return false;
        // Its loops: after the edge across corner c comes the border edge
        // next around that edge's end, within the cut.
        uint32_t loop[kMaxBorder], across[kMaxBorder];
        uint8_t first[kMaxLoops + 1], loops = 0;
        bool used[kMaxBorder] = {};
        size_t placed = 0;
        for (size_t b = 0; b < edges; ++b) {
            if (used[b]) continue;
            if (loops == kMaxLoops) return false;
            first[loops++] = static_cast<uint8_t>(placed);
            uint32_t c = border[b];
            do {
                const size_t at_border = std::find(border, border + edges, c) - border;
                if (at_border == edges || used[at_border]) return false;
                used[at_border] = true;
                loop[placed] = tri_[next3(c)];
                across[placed++] = opp_[c];
                c = next3(c);
                for (size_t turns = 0; stamp_[opp_[c] / 3] == stamp_now_; c = next3(opp_[c]))
                    if (++turns > kMaxFan) return false;
            } while (c != border[b]);
            const size_t begin = first[loops - 1], n = placed - begin;
            if (n < 3 || n > kMaxLoop) return false;
            for (size_t i = begin; i < placed; ++i)
                for (size_t j = begin; j < i; ++j)
                    if (loop[i] == loop[j]) return false;
        }
        first[loops] = static_cast<uint8_t>(placed);
        int before = 0;
        old_points_.clear();
        for (uint32_t t : region_) {
            before += defective(t);
            add_centroid(at(tri_[3 * size_t(t)]), at(tri_[3 * size_t(t) + 1]), at(tri_[3 * size_t(t) + 2]), old_points_);
        }
        if (!before) return false;
        const double limit = allowance(old_points_);
        fills_.clear();
        drafts_.clear();
        int against = 0;
        for (uint8_t l = 0; l < loops; ++l) {
            const int found = triangulate(l, loop + first[l], across + first[l], first[l + 1] - first[l], limit);
            if (found < 0) return false;
            against += found;
        }
        if (against >= before || fills_.size() > region_.size()) return false;
        // No two loops' triangles join the same two vertices, and none crosses another.
        if (loops > 1) {
            std::vector<uint64_t> &keys = keys_;
            keys.clear();
            for (const Draft &d : drafts_)
                for (int k = 0; k < 3; ++k) keys.push_back(surface_edge_key(d.v[k], d.v[(k + 1) % 3]));
            std::sort(keys.begin(), keys.end());
            for (size_t i = 2; i < keys.size(); ++i)
                if (keys[i] == keys[i - 2]) return false;
        }
        if (!clear()) return false;
        // The cut's vertices go; the loops' get a corner of the new triangles.
        for (uint32_t t : region_)
            for (int k = 0; k < 3; ++k) corner_of_[tri_[3 * size_t(t) + k]] = kNone;
        uint8_t owner[kMaxLoop][kMaxLoop];  // per chord (i < j) of the loop in hand: 1 + the corner across it, among its fills
        size_t loop_start = 0;  // the first fill of the loop in hand
        for (size_t q = 0; q < fills_.size(); ++q) {
            const Fill &fill = fills_[q];
            if (q == 0 || fills_[q - 1].loop != fill.loop) {
                std::memset(owner, 0, sizeof owner);
                loop_start = q;
            }
            const size_t begin = first[fill.loop], n = first[fill.loop + 1] - begin;
            const uint32_t t = region_[q], corners[3] = {3 * t, 3 * t + 1, 3 * t + 2};
            const uint8_t at_loop[3] = {fill.i, fill.k, fill.j};
            for (int k = 0; k < 3; ++k) {
                tri_[corners[k]] = loop[begin + at_loop[k]];
                corner_of_[loop[begin + at_loop[k]]] = corners[k];
            }
            std::copy_n(fill.normal, 3, &ref_[3 * size_t(t)]);
            // The side across corner k runs from loop vertex `from` to `to`.
            for (int k = 0; k < 3; ++k) {
                const uint8_t from = at_loop[(k + 1) % 3], to = at_loop[(k + 2) % 3];
                const uint8_t lo = std::min(from, to), hi = std::max(from, to);
                if (hi - lo == 1 || (lo == 0 && hi == n - 1)) {
                    const uint32_t outside = across[begin + from];
                    opp_[corners[k]] = outside;
                    opp_[outside] = corners[k];
                } else if (owner[lo][hi]) {
                    const size_t other = loop_start + (owner[lo][hi] - 1) / 3;
                    const uint32_t corner = 3 * region_[other] + (owner[lo][hi] - 1) % 3;
                    opp_[corners[k]] = corner;
                    opp_[corner] = corners[k];
                } else {
                    owner[lo][hi] = static_cast<uint8_t>(1 + 3 * (q - loop_start) + k);
                }
            }
        }
        for (size_t q = fills_.size(); q < region_.size(); ++q) {
            const size_t t = region_[q];
            tri_[3 * t] = tri_[3 * t + 1] = tri_[3 * t + 2] = kNone;
        }
        for (uint32_t t : region_) {
            touched_[t] = 1;
            changed(t);
        }
        report_.removed += region_.size() - fills_.size();
        ++report_.refilled;
        cuts_ += loops > 1;
        return true;
    }

    // Removes defective triangle t with the hole of one of its vertices, of
    // a vertex of a triangle it crosses, of two or all three of its own, of
    // a crossing triangle's, of both triangles' or of the defective triangles
    // around it: the first that refills.
    bool mend(uint32_t t) {
        const uint32_t own[3] = {tri_[3 * size_t(t)], tri_[3 * size_t(t) + 1], tri_[3 * size_t(t) + 2]};
        uint32_t partners[kMaxPartners];
        size_t found = 0;
        for (auto use = uses_of(t); use != uses_.end() && use->first == t && found < kMaxPartners; ++use)
            if (!pair_gone_[use->second]) {
                const auto &pair = pairs_[use->second];
                partners[found++] = pair.first == t ? pair.second : pair.first;
            }
        uint32_t others[3 * kMaxPartners];
        for (size_t i = 0; i < found; ++i) std::copy_n(&tri_[3 * size_t(partners[i])], 3, others + 3 * i);
        // Single vertices, those off sharp features first.
        for (int pass = 0; pass < 2; ++pass) {
            for (uint32_t v : own)
                if (sharp(v) == (pass == 1) && refill(&v, 1)) return true;
            for (size_t i = 0; i < 3 * found; ++i)
                if (sharp(others[i]) == (pass == 1) && refill(&others[i], 1)) return true;
        }
        for (int k = 0; k < 3; ++k) {
            const uint32_t pair[2] = {own[k], own[(k + 1) % 3]};
            if (refill(pair, 2)) return true;
        }
        if (refill(own, 3)) return true;
        uint32_t set[kMaxSet];
        for (size_t i = 0; i < found; ++i) {
            if (refill(others + 3 * i, 3)) return true;
            size_t count = 0;
            for (uint32_t v : own) set[count++] = v;
            for (int k = 0; k < 3; ++k) {
                const uint32_t v = others[3 * i + k];
                if (std::find(set, set + count, v) == set + count) set[count++] = v;
            }
            if (count > 3 && refill(set, count)) return true;
        }
        // The vertices of the defective triangles around its own.
        size_t count = 0;
        bool full = false;
        for (uint32_t v : own) set[count++] = v;
        for (uint32_t v : own) {
            fan_.clear();
            if (corner_of_[v] == kNone || !walk(corner_of_[v], &fan_, kMaxFan)) continue;
            for (uint32_t corner : fan_) {
                if (!defective(corner / 3)) continue;
                for (uint32_t c : {next3(corner), prev3(corner)})
                    if (std::find(set, set + count, tri_[c]) == set + count) {
                        if (count == kMaxSet) full = true;
                        else set[count++] = tri_[c];
                    }
            }
        }
        return count > 3 && !full && refill(set, count);
    }

    void mend() {
        if (!tree_ready_) return;
        mark_.assign(nv_, 0);
        std::vector<uint32_t> todo;
        for (int pass = 0; pass < kMendPasses; ++pass) {
            todo.clear();
            for (size_t t = 0; t < nt_; ++t)
                if (alive(t) && defective(t)) todo.push_back(static_cast<uint32_t>(t));
            if (todo.empty()) break;
            bool progress = false;
            for (uint32_t t : todo)
                if (alive(t) && defective(t) && mend(t)) progress = true;
            if (!progress) break;
            measure();
        }
    }

    // ------------------------------------------------------------ close vertices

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

    // Pairs (a vertex, a later vertex closer to it than the spacing), in
    // order of the later vertex, then the earlier; without a spacing, those
    // at one position. A grid of cells two spacings wide holds the vertices:
    // those within the spacing of a point lie in at most eight cells.
    void close_pairs(std::vector<std::pair<uint32_t, uint32_t>> &pairs) const {
        // A spacing below the positions' own steps tells no two of them apart but those at one position.
        double extent = 0;
        for (double value : pos_) extent = std::fmax(extent, std::fabs(value));
        if (!(s_.spacing > 0) || !(extent < 0x1p50 * s_.spacing)) return coincident(pairs);
        pairs.clear();
        const double cell = 2 * s_.spacing, reach2 = s_.spacing * s_.spacing;
        size_t used = 0;
        for (size_t v = 0; v < nv_; ++v) used += corner_of_[v] != kNone;
        size_t capacity = 16;
        while (capacity < 2 * used + 2) capacity *= 2;
        std::vector<uint32_t> head(capacity, kNone), next(nv_, kNone);
        const auto cell_of = [&](const double *p, double shift, int64_t *key) {
            for (int k = 0; k < 3; ++k) key[k] = static_cast<int64_t>(std::floor((p[k] + shift) / cell));
        };
        // The table entry of a cell: where its first vertex is, or would go.
        const auto entry = [&](const int64_t *key) {
            uint64_t hash = 0x9e3779b97f4a7c15ULL;
            for (int k = 0; k < 3; ++k) {
                hash = (hash ^ static_cast<uint64_t>(key[k])) * 0xff51afd7ed558ccdULL;
                hash ^= hash >> 33;
            }
            for (size_t i = hash & (capacity - 1);; i = (i + 1) & (capacity - 1)) {
                if (head[i] == kNone) return i;
                int64_t other[3];
                cell_of(at(head[i]), 0, other);
                if (other[0] == key[0] && other[1] == key[1] && other[2] == key[2]) return i;
            }
        };
        for (size_t v = 0; v < nv_; ++v) {
            if (corner_of_[v] == kNone) continue;
            int64_t key[3];
            cell_of(at(static_cast<uint32_t>(v)), 0, key);
            const size_t i = entry(key);
            next[v] = head[i];
            head[i] = static_cast<uint32_t>(v);
        }
        std::vector<std::vector<std::pair<uint32_t, uint32_t>>> found(chunks_of(nv_, kChunk));
        parallel_chunks(found.size(), s_.threads, [&](size_t chunk) {
            const size_t stop = std::min(nv_, (chunk + 1) * kChunk);
            std::vector<uint32_t> earlier;
            for (size_t v = chunk * kChunk; v < stop; ++v) {
                if (corner_of_[v] == kNone) continue;
                const double *p = at(static_cast<uint32_t>(v));
                int64_t lo[3], hi[3], key[3];
                cell_of(p, -s_.spacing, lo);
                cell_of(p, s_.spacing, hi);
                earlier.clear();
                for (key[0] = lo[0]; key[0] <= hi[0]; ++key[0])
                    for (key[1] = lo[1]; key[1] <= hi[1]; ++key[1])
                        for (key[2] = lo[2]; key[2] <= hi[2]; ++key[2])
                            for (uint32_t u = head[entry(key)]; u != kNone; u = next[u])
                                if (u < v && distance2(at(u), p) < reach2) earlier.push_back(u);
                std::sort(earlier.begin(), earlier.end());
                for (uint32_t u : earlier) found[chunk].emplace_back(u, static_cast<uint32_t>(v));
            }
        });
        for (const auto &part : found) pairs.insert(pairs.end(), part.begin(), part.end());
    }

    // Moves vertex v to p (rounded to single precision) when its triangles
    // stay sound, none more bad and all close to the surface.
    bool shift(uint32_t v, const double *p) {
        if (corner_of_[v] == kNone) return false;
        fk_.clear();
        if (!walk(corner_of_[v], &fk_, kMaxFan)) return false;
        int before = 0;
        for (uint32_t corner : fk_) before += bad(shape_of(corner / 3));
        const double rounded[3] = {static_cast<double>(static_cast<float>(p[0])), static_cast<double>(static_cast<float>(p[1])),
                                   static_cast<double>(static_cast<float>(p[2]))};
        return place(v, rounded, before, true);
    }

    // Moves vertex v kApart spacings toward the centre of its neighbours.
    bool aside(uint32_t v) {
        if (!(s_.spacing > 0) || corner_of_[v] == kNone) return false;
        fk_.clear();
        const size_t n = walk(corner_of_[v], &fk_, kMaxFan);
        if (!n) return false;
        double centre[3] = {0, 0, 0}, p[3];
        for (uint32_t corner : fk_)
            for (int k = 0; k < 3; ++k) centre[k] += at(tri_[next3(corner)])[k] / static_cast<double>(n);
        const double length = std::sqrt(distance2(centre, at(v)));
        if (!(length > 0)) return false;
        for (int k = 0; k < 3; ++k) p[k] = at(v)[k] + kApart * s_.spacing / length * (centre[k] - at(v)[k]);
        return shift(v, p);
    }

    // Parts vertices u and w, which are closer than the spacing: one merges
    // into the other along the edge that joins them, or is cut out with its
    // triangles; else one moves straight away from the other, a short step
    // or further toward the centre of its neighbours, or by the last
    // resort step.
    bool part(uint32_t u, uint32_t w) {
        uint32_t edge = kNone;  // the corner at u of an edge to w
        fk_.clear();
        if (walk(corner_of_[u], &fk_, kMaxFan))
            for (uint32_t corner : fk_)
                if (tri_[next3(corner)] == w) edge = corner;
        const bool same = same_point(at(u), at(w));
        if (edge != kNone) {
            if (same ? collapse(edge, false, true) : collapse(edge, false, false) || collapse(edge, true, false)) return true;
            if (refill(&w, 1) || refill(&u, 1)) return true;
        }
        if (!same) {
            const double length = std::sqrt(distance2(at(u), at(w))), scale = kApart * s_.spacing / length;
            double p[3], q[3];
            for (int k = 0; k < 3; ++k) {
                p[k] = at(u)[k] + scale * (at(w)[k] - at(u)[k]);
                q[k] = at(w)[k] + scale * (at(u)[k] - at(w)[k]);
            }
            if (shift(w, p) || shift(u, q)) return true;
        }
        return aside(w) || aside(u) || relocate(w, false) || relocate(u, false) || nudge(w) || nudge(u);
    }

    void separate() {
        std::vector<std::pair<uint32_t, uint32_t>> pairs;
        const double reach2 = s_.spacing * s_.spacing;
        for (int pass = 0; pass < kSeparatePasses; ++pass) {
            close_pairs(pairs);
            if (pairs.empty()) break;
            bool progress = false;
            for (const auto &pair : pairs) {
                if (corner_of_[pair.first] == kNone || corner_of_[pair.second] == kNone) continue;
                const double apart2 = distance2(at(pair.first), at(pair.second));
                if ((apart2 == 0 || apart2 < reach2) && part(pair.first, pair.second)) progress = true;
            }
            if (!progress) break;
            measure();
        }
        close_pairs(pairs);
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
        for (size_t t = 0; t < nt_; ++t) {
            if (!alive(t)) continue;
            const Shape s = shape_of(t);
            if (s.degenerate || s.facing < 0) ++report_.folded;
            else if (s.height < s_.spacing) ++report_.thin;
        }
        for (uint8_t gone : pair_gone_) report_.crossing += !gone;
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
    std::vector<uint8_t> pinned_;      // per vertex: its triangles are not one fan an operation may change
    std::vector<uint32_t> fd_, fk_;    // fans of an operation
    std::vector<double> old_points_, new_points_, x_, y_, z_, f_;
    // The tree of triangle boxes and the crossings it found.
    bool tree_ready_ = false;
    std::vector<uint32_t> slots_;      // triangles in tree order
    std::vector<uint32_t> place_;      // per triangle: its place in slots_
    std::vector<Box> boxes_;           // per tree node
    size_t leaves_ = 0, first_leaf_ = 1;
    std::vector<std::pair<uint32_t, uint32_t>> pairs_;  // crossing triangles
    std::vector<uint8_t> pair_gone_;   // per pair: one of its triangles changed since
    std::vector<std::pair<uint32_t, uint32_t>> uses_;   // (triangle, pair), sorted
    std::vector<uint32_t> stamp_;      // per triangle: the operation that changes it, when stamp_now_
    uint32_t stamp_now_ = 0;
    std::vector<Draft> drafts_;
    // Holes.
    std::vector<uint32_t> mark_;       // per vertex: joined to the loop vertex in hand outside the cut, when mark_now_
    uint32_t mark_now_ = 0;
    std::vector<uint32_t> region_, fan_, sorted_;
    std::vector<double> points_, values_, normals_;
    std::vector<Candidate> candidates_;
    std::vector<Fill> fills_;
    std::vector<uint64_t> keys_;
    size_t cuts_ = 0;                  // cuts that left more than one hole
    size_t failed_ = 0;                // cuts that could not be refilled
    size_t shells_ = 0;                // shells drop_specks left
    RepairReport report_;
};

}  // namespace

RepairReport repair_surface(const MeshField &field, const RepairSettings &settings, Surface &surface) {
    return Repairer(field, settings, surface).run();
}

}  // namespace rsdf
