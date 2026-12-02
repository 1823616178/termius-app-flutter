import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../theme/flutter_material.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';

/// Total number of individual native 3D flying swords forming the global
/// Sword Array (百剑归宗 · 万剑剑阵).
const int kSwordArrayCount = 100;

/// Full grand-cycle duration in seconds:
/// - 0.0s .. 2.45s: All 100 flying swords streak in from all 3D directions and
///   converge into the 4-tier 3D Sword Array with a formation-lock shockwave.
/// - 2.45s .. 5.95s: Completed 100-sword 3D formation rotates in interlocking
///   counter-spinning planes with harmonic sword ripples and metallic speculars.
/// - 5.95s .. 7.60s: Radiant outward dispersion (万剑齐发) setting up the next
///   seamless convergence cycle from all directions.
const double kSwordArrayCycleSeconds = 7.6;

/// Initial phase offset on widget mount so the very first rendered frame
/// already shows dozens of flying swords visibly streaking inward from all
/// directions, before the full 100-sword wave locks into the 3D Sword Array.
const double kSwordArrayInitialPhase = 0.62;

/// Frozen phase used when system reduced-motion accessibility is enabled
/// (shows the majestic fully-formed 100-sword 3D array with zero ticking).
const double kSwordArrayReducedMotionPhase = 3.4;

/// Immutable 3D vector for the native software-to-GPU 3D geometry pipeline.
final class Vec3 {
  const Vec3(this.x, this.y, this.z);

  static const Vec3 zero = Vec3(0, 0, 0);
  static const Vec3 unitX = Vec3(1, 0, 0);
  static const Vec3 unitY = Vec3(0, 1, 0);
  static const Vec3 unitZ = Vec3(0, 0, 1);

  final double x;
  final double y;
  final double z;

  Vec3 operator +(Vec3 o) => Vec3(x + o.x, y + o.y, z + o.z);
  Vec3 operator -(Vec3 o) => Vec3(x - o.x, y - o.y, z - o.z);
  Vec3 operator -() => Vec3(-x, -y, -z);
  Vec3 operator *(double s) => Vec3(x * s, y * s, z * s);

  double dot(Vec3 o) => x * o.x + y * o.y + z * o.z;

  Vec3 cross(Vec3 o) => Vec3(
        y * o.z - z * o.y,
        z * o.x - x * o.z,
        x * o.y - y * o.x,
      );

  double get lengthSquared => x * x + y * y + z * z;
  double get length => math.sqrt(lengthSquared);

  Vec3 normalized() {
    final len = length;
    if (len <= 1e-9) return unitZ;
    final inv = 1.0 / len;
    return Vec3(x * inv, y * inv, z * inv);
  }

  static Vec3 lerp(Vec3 a, Vec3 b, double t) => Vec3(
        a.x + (b.x - a.x) * t,
        a.y + (b.y - a.y) * t,
        a.z + (b.z - a.z) * t,
      );

  static Vec3 rotateEuler(Vec3 v, double rx, double ry, double rz) {
    final sx = math.sin(rx);
    final cx = math.cos(rx);
    final y1 = v.y * cx - v.z * sx;
    final z1 = v.y * sx + v.z * cx;

    final sy = math.sin(ry);
    final cy = math.cos(ry);
    final x2 = v.x * cy + z1 * sy;
    final z2 = -v.x * sy + z1 * cy;

    final sz = math.sin(rz);
    final cz = math.cos(rz);
    final x3 = x2 * cz - y1 * sz;
    final y3 = x2 * sz + y1 * cz;
    return Vec3(x3, y3, z2);
  }
}

/// Material group tag for each triangle of a 3D Chinese Jian (飞剑) mesh.
enum SwordPartMaterial {
  blade,
  guard,
  hilt,
}

/// Face index triple with associated material part.
final class SwordMeshFace {
  const SwordMeshFace(this.a, this.b, this.c, this.material);

  final int a;
  final int b;
  final int c;
  final SwordPartMaterial material;
}

/// True 3D sculpted classical Chinese Jian (飞剑) mesh plus central Zhen-Yan
/// (阵眼) crystal mesh, with mathematically verified outward face winding.
final class SwordMesh3d {
  SwordMesh3d._(this.vertices, this.faces);

  final List<Vec3> vertices;
  final List<SwordMeshFace> faces;

  /// Sculpted 3D Chinese Jian oriented along local +Z (tip at +0.58, pommel at -0.44).
  ///
  /// Features a 4-bevel diamond cross-section blade with sharp central spine
  /// ridge (剑脊) so every blade catches crisp metallic specular contrast, a
  /// winged 3D Chinese crossguard (剑格), and a faceted hilt & pommel (剑柄/剑首).
  static final SwordMesh3d jian = _buildJian();

  /// Elongated 3D faceted crystal bipyramid for the Sword Array's central
  /// Zhen-Yan (阵眼).
  static final SwordMesh3d zhenYanCore = _buildZhenYanCore();

  static List<SwordMeshFace> _orientOutward(
    List<Vec3> verts,
    List<SwordMeshFace> rawFaces,
    Vec3 partCenter,
  ) {
    final out = <SwordMeshFace>[];
    for (final f in rawFaces) {
      final v0 = verts[f.a];
      final v1 = verts[f.b];
      final v2 = verts[f.c];
      final n = (v1 - v0).cross(v2 - v0);
      final centroid = (v0 + v1 + v2) * (1.0 / 3.0) - partCenter;
      if (n.dot(centroid) < 0) {
        out.add(SwordMeshFace(f.a, f.c, f.b, f.material));
      } else {
        out.add(f);
      }
    }
    return List.unmodifiable(out);
  }

  static SwordMesh3d _buildJian() {
    // Vertices:
    // Blade: 0=tip, 1..4=shoulder diamond, 5..8=base diamond
    // Crossguard: 9=front, 10=back, 11=left wing, 12=right wing, 13=top boss, 14=bottom boss
    // Hilt & Pommel: 15..18=grip collar, 19..22=pommel swell, 23=pommel tip
    const verts = <Vec3>[
      // Blade (0..8)
      Vec3(0.0, 0.0, 0.58), // 0: razor tip
      Vec3(-0.064, 0.0, 0.27), // 1: shoulder left edge
      Vec3(0.0, 0.028, 0.27), // 2: shoulder top ridge
      Vec3(0.064, 0.0, 0.27), // 3: shoulder right edge
      Vec3(0.0, -0.028, 0.27), // 4: shoulder bottom ridge
      Vec3(-0.086, 0.0, -0.16), // 5: base left edge
      Vec3(0.0, 0.036, -0.16), // 6: base top ridge
      Vec3(0.086, 0.0, -0.16), // 7: base right edge
      Vec3(0.0, -0.036, -0.16), // 8: base bottom ridge

      // Winged Chinese Jian Crossguard (9..14)
      Vec3(0.0, 0.0, -0.13), // 9: guard front tip
      Vec3(0.0, 0.0, -0.25), // 10: guard rear socket
      Vec3(-0.205, 0.0, -0.195), // 11: guard left wing
      Vec3(0.205, 0.0, -0.195), // 12: guard right wing
      Vec3(0.0, 0.056, -0.195), // 13: guard top boss
      Vec3(0.0, -0.056, -0.195), // 14: guard bottom boss

      // Hilt & Pommel (15..23)
      Vec3(-0.036, 0.0, -0.23), // 15: grip collar left
      Vec3(0.0, 0.028, -0.23), // 16: grip collar top
      Vec3(0.036, 0.0, -0.23), // 17: grip collar right
      Vec3(0.0, -0.028, -0.23), // 18: grip collar bottom
      Vec3(-0.044, 0.0, -0.38), // 19: pommel swell left
      Vec3(0.0, 0.034, -0.38), // 20: pommel swell top
      Vec3(0.044, 0.0, -0.38), // 21: pommel swell right
      Vec3(0.0, -0.034, -0.38), // 22: pommel swell bottom
      Vec3(0.0, 0.0, -0.45), // 23: pommel tail point
    ];

    final bladeFaces = _orientOutward(
      verts,
      const [
        // Tip pyramid (4 tris)
        SwordMeshFace(0, 2, 1, SwordPartMaterial.blade),
        SwordMeshFace(0, 3, 2, SwordPartMaterial.blade),
        SwordMeshFace(0, 4, 3, SwordPartMaterial.blade),
        SwordMeshFace(0, 1, 4, SwordPartMaterial.blade),
        // Upper-left bevel (2 tris)
        SwordMeshFace(1, 2, 6, SwordPartMaterial.blade),
        SwordMeshFace(1, 6, 5, SwordPartMaterial.blade),
        // Upper-right bevel (2 tris)
        SwordMeshFace(2, 3, 7, SwordPartMaterial.blade),
        SwordMeshFace(2, 7, 6, SwordPartMaterial.blade),
        // Lower-right bevel (2 tris)
        SwordMeshFace(3, 4, 8, SwordPartMaterial.blade),
        SwordMeshFace(3, 8, 7, SwordPartMaterial.blade),
        // Lower-left bevel (2 tris)
        SwordMeshFace(4, 1, 5, SwordPartMaterial.blade),
        SwordMeshFace(4, 5, 8, SwordPartMaterial.blade),
      ],
      const Vec3(0.0, 0.0, 0.12),
    );

    final guardFaces = _orientOutward(
      verts,
      const [
        SwordMeshFace(9, 13, 11, SwordPartMaterial.guard),
        SwordMeshFace(9, 12, 13, SwordPartMaterial.guard),
        SwordMeshFace(9, 14, 12, SwordPartMaterial.guard),
        SwordMeshFace(9, 11, 14, SwordPartMaterial.guard),
        SwordMeshFace(10, 11, 13, SwordPartMaterial.guard),
        SwordMeshFace(10, 13, 12, SwordPartMaterial.guard),
        SwordMeshFace(10, 12, 14, SwordPartMaterial.guard),
        SwordMeshFace(10, 14, 11, SwordPartMaterial.guard),
      ],
      const Vec3(0.0, 0.0, -0.195),
    );

    final hiltFaces = _orientOutward(
      verts,
      const [
        // Grip shaft (8 tris)
        SwordMeshFace(15, 16, 20, SwordPartMaterial.hilt),
        SwordMeshFace(15, 20, 19, SwordPartMaterial.hilt),
        SwordMeshFace(16, 17, 21, SwordPartMaterial.hilt),
        SwordMeshFace(16, 21, 20, SwordPartMaterial.hilt),
        SwordMeshFace(17, 18, 22, SwordPartMaterial.hilt),
        SwordMeshFace(17, 22, 21, SwordPartMaterial.hilt),
        SwordMeshFace(18, 15, 19, SwordPartMaterial.hilt),
        SwordMeshFace(18, 19, 22, SwordPartMaterial.hilt),
        // Pommel end pyramid (4 tris, rendered with guard metallic gold)
        SwordMeshFace(23, 19, 20, SwordPartMaterial.guard),
        SwordMeshFace(23, 20, 21, SwordPartMaterial.guard),
        SwordMeshFace(23, 21, 22, SwordPartMaterial.guard),
        SwordMeshFace(23, 22, 19, SwordPartMaterial.guard),
      ],
      const Vec3(0.0, 0.0, -0.33),
    );

    return SwordMesh3d._(
      List.unmodifiable(verts),
      List.unmodifiable([...bladeFaces, ...guardFaces, ...hiltFaces]),
    );
  }

  static SwordMesh3d _buildZhenYanCore() {
    const verts = <Vec3>[
      Vec3(0.0, 0.36, 0.0), // 0: top apex
      Vec3(0.0, -0.36, 0.0), // 1: bottom apex
      Vec3(0.22, 0.0, 0.0), // 2: +X
      Vec3(0.0, 0.0, 0.22), // 3: +Z
      Vec3(-0.22, 0.0, 0.0), // 4: -X
      Vec3(0.0, 0.0, -0.22), // 5: -Z
    ];
    final faces = _orientOutward(
      verts,
      const [
        SwordMeshFace(0, 3, 2, SwordPartMaterial.guard),
        SwordMeshFace(0, 4, 3, SwordPartMaterial.guard),
        SwordMeshFace(0, 5, 4, SwordPartMaterial.guard),
        SwordMeshFace(0, 2, 5, SwordPartMaterial.guard),
        SwordMeshFace(1, 2, 3, SwordPartMaterial.guard),
        SwordMeshFace(1, 3, 4, SwordPartMaterial.guard),
        SwordMeshFace(1, 4, 5, SwordPartMaterial.guard),
        SwordMeshFace(1, 5, 2, SwordPartMaterial.guard),
      ],
      Vec3.zero,
    );
    return SwordMesh3d._(List.unmodifiable(verts), faces);
  }
}

/// Visual lineage of a flying sword within the 100-sword array.
enum SwordPaletteKind {
  imperialGold,
  celadonJade,
  crimsonSeal,
}

/// Deterministic specification for one of the 100 flying swords.
final class SwordSpec {
  const SwordSpec({
    required this.index,
    required this.tier,
    required this.slotIndex,
    required this.tierCount,
    required this.formationRadius,
    required this.planeTiltX,
    required this.planeTiltZ,
    required this.baseAngle,
    required this.spinSpeed,
    required this.elevationAngle,
    required this.radialOutTilt,
    required this.scale,
    required this.arriveDelay,
    required this.scatterDelay,
    required this.spawnDir,
    required this.scatterDir,
    required this.swirlAxis,
    required this.arcAmp,
    required this.spawnDist,
    required this.palette,
  });

  final int index;
  final int tier; // 0: Inner Crown (12), 1: Main Wheel (24), 2: Jade Ring (36), 3: Spherical Escort (28)
  final int slotIndex;
  final int tierCount;
  final double formationRadius;
  final double planeTiltX;
  final double planeTiltZ;
  final double baseAngle;
  final double spinSpeed;
  final double elevationAngle;
  final double radialOutTilt;
  final double scale;
  final double arriveDelay;
  final double scatterDelay;
  final Vec3 spawnDir;
  final Vec3 scatterDir;
  final Vec3 swirlAxis;
  final double arcAmp;
  final double spawnDist;
  final SwordPaletteKind palette;
}

/// Evaluated 3D rigid-body pose of a flying sword at a given instant.
final class SwordPose3d {
  const SwordPose3d({
    required this.position,
    required this.right,
    required this.up,
    required this.forward,
    required this.flightIntensity,
    required this.formationLock,
    required this.visibility,
  });

  final Vec3 position;
  final Vec3 right;
  final Vec3 up;
  final Vec3 forward;

  /// 1.0 during high-speed fly-in / scatter, ~0.25 while cruising in formation.
  final double flightIntensity;

  /// 0.0 while far away, 1.0 once locked into its sword-array slot.
  final double formationLock;

  /// Smooth edge fade-in/out [0..1] when entering/leaving the deep far shell.
  final double visibility;
}

/// Pure 3D simulation driving all 100 flying swords (四面八方飞来结成剑阵).
final class SwordArraySimulation {
  SwordArraySimulation._();

  static const double primaryTiltX = 0.42;
  static const double primaryTiltZ = -0.12;
  static const double jadeTiltX = -0.84;
  static const double jadeTiltZ = 0.50;
  static const double escortTiltX = 0.80;
  static const double escortTiltZ = -0.58;

  static const double arriveDuration = 1.32;
  static const double scatterStartBase = 5.95;
  static const double scatterDuration = 1.15;

  /// Immutable list of all 100 flying swords in the formation.
  static final List<SwordSpec> swords = _build100Swords();

  static double _hash01(int seed) {
    var x = (seed * 1103515245 + 12345) & 0x7fffffff;
    x = ((x >> 16) ^ x) * 0x45d9f3b;
    x = ((x >> 16) ^ x) & 0x7fffffff;
    return (x % 10000) / 10000.0;
  }

  static Vec3 _fibonacciDirection(int rank, int total) {
    final u = (rank + 0.5) / total;
    final y = 1.0 - 2.0 * u;
    final r = math.sqrt((1.0 - y * y).clamp(0.0, 1.0));
    final phi = rank * 2.3999632297286533; // Golden angle
    var x = math.cos(phi) * r;
    var z = math.sin(phi) * r;
    // Keep all 8 3D octants richly populated while guiding near-camera (+Z)
    // trajectories cleanly around the periphery of the camera lens so swords
    // sweep dramatically in from the foreground corners without clipping the
    // near plane.
    if (z > 0.54) {
      z = 0.54 - (z - 0.54) * 0.35;
      final xyLen = math.sqrt(x * x + y * y);
      final targetXy = math.sqrt((1.0 - z * z).clamp(0.01, 1.0));
      if (xyLen > 1e-6) {
        final scale = targetXy / xyLen;
        x *= scale;
        return Vec3(x, y * scale, z).normalized();
      }
      return Vec3(targetXy, 0.0, z).normalized();
    }
    return Vec3(x, y, z).normalized();
  }

  static List<SwordSpec> _build100Swords() {
    // Tier breakdown: 12 + 24 + 36 + 28 = 100 flying swords.
    const tierCounts = [12, 24, 36, 28];
    assert(tierCounts[0] + tierCounts[1] + tierCounts[2] + tierCounts[3] == kSwordArrayCount);

    final list = <SwordSpec>[];
    var globalIdx = 0;

    for (var tier = 0; tier < tierCounts.length; tier++) {
      final count = tierCounts[tier];
      for (var slot = 0; slot < count; slot++) {
        final i = globalIdx++;
        // Coprime permutation across 100 directions so neighboring slots fly
        // in from dramatically contrasting directions across all 8 3D octants.
        final spawnRank = (i * 37 + 13) % kSwordArrayCount;
        final scatterRank = (i * 61 + 47) % kSwordArrayCount;
        final spawnDir = _fibonacciDirection(spawnRank, kSwordArrayCount);
        final scatterDir = _fibonacciDirection(scatterRank, kSwordArrayCount);

        final h0 = _hash01(i * 3 + 7);
        final h1 = _hash01(i * 5 + 19);
        final h2 = _hash01(i * 11 + 31);

        final swirlBase = Vec3(h0 - 0.5, 0.65 + h1 * 0.6, h2 - 0.5).normalized();
        final swirlAxis = swirlBase.cross(spawnDir).lengthSquared > 0.04
            ? swirlBase
            : const Vec3(0.0, 1.0, 0.25).normalized();

        late final double radius;
        late final double tiltX;
        late final double tiltZ;
        late final double baseAngle;
        late final double spinSpeed;
        late final double elevAngle;
        late final double outTilt;
        late final double scale;
        late final double arriveDelay;
        late final double scatterDelay;
        late final SwordPaletteKind palette;

        switch (tier) {
          case 0:
            // Tier 0: 12 Inner Vanguard Imperial Sword Lotus (阵心十二金剑莲)
            radius = 0.88;
            tiltX = primaryTiltX;
            tiltZ = primaryTiltZ;
            baseAngle = (slot / count) * math.pi * 2.0;
            spinSpeed = 0.85;
            elevAngle = 0.0;
            outTilt = 0.92; // Radiant lotus blades pointing proudly outward
            scale = 0.64;
            arriveDelay = (slot / count) * 0.30;
            scatterDelay = 0.30 + (slot / count) * 0.16;
            palette = SwordPaletteKind.imperialGold;
          case 1:
            // Tier 1: 24 Primary Sword Wheel (二十四天罡剑轮)
            radius = 1.50;
            tiltX = primaryTiltX;
            tiltZ = primaryTiltZ;
            baseAngle = (slot / count) * math.pi * 2.0 + math.pi / count;
            spinSpeed = 0.68;
            elevAngle = 0.0;
            outTilt = 0.48; // Razor-sharp whirling blade halo
            scale = 0.56;
            arriveDelay = 0.14 + (slot / count) * 0.44;
            scatterDelay = 0.18 + (slot / count) * 0.22;
            palette = slot % 6 == 0
                ? SwordPaletteKind.crimsonSeal
                : SwordPaletteKind.imperialGold;
          case 2:
            // Tier 2: 36 Counter-Rotating Jade Gyroscopic Array (三十六青冥剑阵)
            radius = 2.04;
            tiltX = jadeTiltX;
            tiltZ = jadeTiltZ;
            baseAngle = (slot / count) * math.pi * 2.0;
            spinSpeed = -0.58;
            elevAngle = 0.0;
            outTilt = 0.22;
            scale = 0.50;
            arriveDelay = 0.24 + (slot / count) * 0.54;
            scatterDelay = 0.08 + (slot / count) * 0.26;
            palette = SwordPaletteKind.celadonJade;
          default:
            // Tier 3: 28 Cross-Inclined Celestial Armillary Escort (二十八周天星剑)
            radius = 2.38;
            // 20 swords form the counter-inclined outer armillary ring; 8 form
            // upper/lower polar meridian crown arcs for true spherical 3D volume.
            if (slot < 20) {
              elevAngle = 0.0;
              tiltX = escortTiltX;
              tiltZ = escortTiltZ;
              baseAngle = (slot / 20) * math.pi * 2.0;
              spinSpeed = 0.46;
              outTilt = 0.18;
            } else {
              final polarSlot = slot - 20;
              final sign = polarSlot.isEven ? 1.0 : -1.0;
              elevAngle = sign * 0.92; // Upper & lower celestial sword crowns
              tiltX = primaryTiltX * 0.5;
              tiltZ = primaryTiltZ * 0.5;
              baseAngle = (polarSlot / 8) * math.pi * 2.0;
              spinSpeed = -0.52 * sign;
              outTilt = 0.28;
            }
            scale = 0.47;
            arriveDelay = 0.34 + (slot / count) * 0.62;
            scatterDelay = (slot / count) * 0.28;
            palette = slot % 2 == 0
                ? SwordPaletteKind.imperialGold
                : SwordPaletteKind.celadonJade;
        }

        list.add(
          SwordSpec(
            index: i,
            tier: tier,
            slotIndex: slot,
            tierCount: count,
            formationRadius: radius,
            planeTiltX: tiltX,
            planeTiltZ: tiltZ,
            baseAngle: baseAngle,
            spinSpeed: spinSpeed,
            elevationAngle: elevAngle,
            radialOutTilt: outTilt,
            scale: scale,
            arriveDelay: arriveDelay,
            scatterDelay: scatterDelay,
            spawnDir: spawnDir,
            scatterDir: scatterDir,
            swirlAxis: swirlAxis,
            arcAmp: 0.95 + h1 * 1.05,
            spawnDist: 5.1 + h0 * 2.1,
            palette: palette,
          ),
        );
      }
    }

    return List.unmodifiable(list);
  }

  static double _smoothstep(double edge0, double edge1, double x) {
    final t = ((x - edge0) / (edge1 - edge0)).clamp(0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
  }

  /// Overall formation completeness [0..1] across the 100 swords at [phase].
  static double formationCompleteness(double phase) {
    final cycleT = phase % kSwordArrayCycleSeconds;
    final build = _smoothstep(0.55, 2.25, cycleT);
    final decay = 1.0 - _smoothstep(scatterStartBase - 0.10, scatterStartBase + 0.95, cycleT);
    return (build * decay).clamp(0.0, 1.0);
  }

  /// Expanding 3D shockwave progress [0..1] when the sword array locks in,
  /// or -1.0 when inactive.
  static double formationShockwave(double phase) {
    final cycleT = phase % kSwordArrayCycleSeconds;
    const start = 1.78;
    const end = 3.05;
    if (cycleT < start || cycleT > end) return -1.0;
    return (cycleT - start) / (end - start);
  }

  /// Evaluates a sword's formation slot position and proud formation aim
  /// direction in world space at continuous time [phase].
  static (Vec3 pos, Vec3 aim, Vec3 refUp) _formationSlot(
    SwordSpec spec,
    double phase,
    double authBlend,
  ) {
    final tighten = 1.0 - authBlend * 0.075;
    final theta = spec.baseAngle + phase * spec.spinSpeed;
    final wave = math.sin(spec.baseAngle * 3.0 - phase * 2.7 + spec.tier * 0.9);
    final breathe = 1.0 + 0.032 * wave;

    final r = spec.formationRadius * tighten * breathe;
    final cosT = math.cos(theta);
    final sinT = math.sin(theta);

    if (spec.tier == 3 && spec.elevationAngle != 0.0) {
      // Polar celestial crown escort arcs orbiting above and below the main array
      final cosE = math.cos(spec.elevationAngle);
      final sinE = math.sin(spec.elevationAngle);
      final localPos = Vec3(cosT * cosE * r, sinE * r + 0.05 * wave, sinT * cosE * r);
      final dirSign = spec.spinSpeed >= 0 ? 1.0 : -1.0;
      final localTan = Vec3(-sinT * dirSign, 0.0, cosT * dirSign);
      final localRadial = localPos.normalized();
      final localAim = (localTan + localRadial * spec.radialOutTilt).normalized();
      final worldPos = Vec3.rotateEuler(localPos, spec.planeTiltX, phase * 0.14, spec.planeTiltZ);
      final worldAim = Vec3.rotateEuler(localAim, spec.planeTiltX, phase * 0.14, spec.planeTiltZ).normalized();
      final worldUp = worldPos.normalized();
      return (worldPos, worldAim, worldUp);
    }

    // Planar interlocking 3D armillary sword wheels (Tier 0, Tier 1, Tier 2, Tier 3 armillary ring).
    final zWave = (spec.tier == 0 ? 0.10 : 0.06) * wave;
    final localPos = Vec3(cosT * r, sinT * r, zWave);
    final dirSign = spec.spinSpeed >= 0 ? 1.0 : -1.0;
    final localTan = Vec3(-sinT * dirSign, cosT * dirSign, 0.0);
    final localRadial = Vec3(cosT, sinT, 0.0);
    final crownLift = spec.tier == 0 ? 0.24 : (spec.tier == 1 ? 0.10 : 0.04);
    final localAim = (localTan * (1.0 - spec.radialOutTilt * 0.72) +
            localRadial * spec.radialOutTilt +
            Vec3(0.0, 0.0, crownLift))
        .normalized();

    // Gentle 3D precession of the interlocking armillary planes
    final precY = switch (spec.tier) {
      2 => -0.22 * math.sin(phase * 0.36),
      3 => 0.20 * math.cos(phase * 0.32),
      _ => 0.16 * math.sin(phase * 0.42),
    };
    final worldPos = Vec3.rotateEuler(localPos, spec.planeTiltX, precY, spec.planeTiltZ);
    final worldAim = Vec3.rotateEuler(localAim, spec.planeTiltX, precY, spec.planeTiltZ).normalized();
    final planeNormal = Vec3.rotateEuler(Vec3.unitZ, spec.planeTiltX, precY, spec.planeTiltZ).normalized();
    return (worldPos, worldAim, planeNormal);
  }

  /// Evaluates a sword's world position at exact continuous time [phase].
  static (Vec3 pos, double flightIntensity, double formationLock, double visibility)
      _evaluatePosition(SwordSpec spec, double phase, double authBlend) {
    final cycleIndex = (phase / kSwordArrayCycleSeconds).floor();
    final cycleT = phase - cycleIndex * kSwordArrayCycleSeconds;
    final (formPos, _, _) = _formationSlot(spec, phase, authBlend);

    // Slight rotation of spawn direction across grand cycles so repeated loops
    // arrive from fresh directions.
    final cycleRotY = (cycleIndex % 7) * 0.8975979;
    final spawnDir = cycleRotY == 0.0
        ? spec.spawnDir
        : Vec3.rotateEuler(spec.spawnDir, 0.0, cycleRotY, 0.0);
    final scatterDir = cycleRotY == 0.0
        ? spec.scatterDir
        : Vec3.rotateEuler(spec.scatterDir, 0.0, cycleRotY, 0.0);

    final arriveEnd = spec.arriveDelay + arriveDuration;
    final scatterStart = scatterStartBase + spec.scatterDelay;
    final scatterEnd = scatterStart + scatterDuration;

    if (cycleT < spec.arriveDelay) {
      // Waiting just outside the 3D shell before launching inward
      final startPos = spawnDir * spec.spawnDist;
      return (startPos, 1.0, 0.0, 0.0);
    }

    if (cycleT < arriveEnd) {
      // Phase 1: 万剑来朝 — sweeping 3D helical curve from all directions into formation
      final u = ((cycleT - spec.arriveDelay) / arriveDuration).clamp(0.0, 1.0);
      final inv = 1.0 - u;
      // Fast arrival launch with silky deceleration into the formation slot
      final ease = 1.0 - inv * inv * inv;
      final startPos = spawnDir * spec.spawnDist;
      final perp = spawnDir.cross(spec.swirlAxis).normalized();
      final arcFactor = math.sin(u * math.pi) * (1.0 - u * 0.35);
      final pos = Vec3.lerp(startPos, formPos, ease) + perp * (arcFactor * spec.arcAmp);
      final vis = _smoothstep(0.0, 0.14, u);
      final lock = _smoothstep(0.74, 1.0, u);
      final flight = (1.0 - lock * 0.74).clamp(0.26, 1.0);
      return (pos, flight, lock, vis);
    }

    if (cycleT < scatterStart) {
      // Phase 2: 百剑成阵 — locked into the 4-tier 3D rotating Sword Array
      return (formPos, 0.26, 1.0, 1.0);
    }

    if (cycleT < scatterEnd) {
      // Phase 3: 万剑齐发 — radiant outward dispersion in all 3D directions
      final v = ((cycleT - scatterStart) / scatterDuration).clamp(0.0, 1.0);
      final easeOut = v * v * v;
      final endPos = scatterDir * (spec.spawnDist + 1.0);
      final perp = scatterDir.cross(spec.swirlAxis).normalized();
      final arc = perp * (math.sin(v * math.pi) * spec.arcAmp * 0.55);
      final pos = Vec3.lerp(formPos, endPos, easeOut) + arc;
      final vis = 1.0 - _smoothstep(0.76, 1.0, v);
      final lock = 1.0 - _smoothstep(0.0, 0.22, v);
      final flight = (0.26 + (1.0 - lock) * 0.74).clamp(0.26, 1.0);
      return (pos, flight, lock, vis);
    }

    // Past scatterEnd until cycle wraps
    return (scatterDir * (spec.spawnDist + 1.0), 1.0, 0.0, 0.0);
  }

  /// Computes the complete right-handed 3D rigid-body pose of [spec] at [phase].
  static SwordPose3d evaluatePose(
    SwordSpec spec,
    double phase, {
    double authBlend = 0.0,
  }) {
    final (pos, flight, lock, vis) = _evaluatePosition(spec, phase, authBlend);
    final (_, formAim, formRefUp) = _formationSlot(spec, phase, authBlend);

    // Compute smooth flight tangent from finite difference when not fully locked
    Vec3 forward;
    if (lock >= 0.999) {
      forward = formAim;
    } else {
      const eps = 0.014;
      final cycleIndex = (phase / kSwordArrayCycleSeconds).floor();
      final minT = cycleIndex * kSwordArrayCycleSeconds + spec.arriveDelay + 0.002;
      final maxT = cycleIndex * kSwordArrayCycleSeconds + kSwordArrayCycleSeconds - 0.002;
      final tPrev = (phase - eps).clamp(minT, maxT);
      final tNext = (phase + eps).clamp(minT, maxT);
      final (pPrev, _, _, _) = _evaluatePosition(spec, tPrev, authBlend);
      final (pNext, _, _, _) = _evaluatePosition(spec, tNext, authBlend);
      final delta = pNext - pPrev;
      final flightDir = delta.lengthSquared > 1e-8 ? delta.normalized() : formAim;
      forward = Vec3.lerp(flightDir, formAim, lock).normalized();
    }

    // Build flicker-free right-handed orthonormal frame (Right, Up, Forward)
    var refDir = formRefUp;
    if (refDir.cross(forward).lengthSquared < 1e-4) {
      refDir = forward.y.abs() < 0.9 ? Vec3.unitY : Vec3.unitX;
    }
    final r0 = refDir.cross(forward).normalized();
    final u0 = forward.cross(r0).normalized();

    // Subtle dynamic banking roll into turns + gentle shimmer twist in formation
    final bank = (1.0 - lock) * 0.55 * math.sin(spec.index * 0.73 + phase * 2.1) +
        lock * 0.22 * math.sin(phase * 1.4 + spec.baseAngle * 2.0);
    final cb = math.cos(bank);
    final sb = math.sin(bank);
    final right = (r0 * cb + u0 * sb).normalized();
    final up = (u0 * cb - r0 * sb).normalized();

    return SwordPose3d(
      position: pos,
      right: right,
      up: up,
      forward: forward,
      flightIntensity: flight,
      formationLock: lock,
      visibility: vis,
    );
  }

  /// Evaluates a point along the sword's recent 3D trajectory for rendering
  /// volumetric 3D sword-qi trails (剑气光带).
  static Vec3 sampleTrailPoint(
    SwordSpec spec,
    double phase,
    double lagSeconds,
    double authBlend,
  ) {
    final cycleIndex = (phase / kSwordArrayCycleSeconds).floor();
    final cycleStart = cycleIndex * kSwordArrayCycleSeconds;
    final minPhase = cycleStart + spec.arriveDelay;
    final sampleT = phase - lagSeconds;
    if (sampleT <= minPhase) {
      final (p0, _, _, _) = _evaluatePosition(spec, minPhase, authBlend);
      return p0;
    }
    final (p, _, _, _) = _evaluatePosition(spec, sampleT, authBlend);
    return p;
  }
}

/// Pre-allocated zero-churn GPU batch buffer with O(N) 2-pass 8-bit radix sort
/// for depth-sorting thousands of 3D triangles per frame cleanly at 60-120fps.
final class _SwordArrayRenderBuffer {
  _SwordArrayRenderBuffer({int capacity = 4800})
      : _capacity = capacity,
        _triPos = Float32List(capacity * 6),
        _triCol = Int32List(capacity * 3),
        _triKey = Uint16List(capacity),
        _orderA = Int32List(capacity),
        _orderB = Int32List(capacity),
        _sortedPos = Float32List(capacity * 6),
        _sortedCol = Int32List(capacity * 3),
        _histLow = Int32List(256),
        _histHigh = Int32List(256),
        _glowPos = Float32List(640 * 6),
        _glowCol = Int32List(640 * 3);

  final int _capacity;
  final Float32List _triPos;
  final Int32List _triCol;
  final Uint16List _triKey;
  final Int32List _orderA;
  final Int32List _orderB;
  final Float32List _sortedPos;
  final Int32List _sortedCol;
  final Int32List _histLow;
  final Int32List _histHigh;

  // Separate lightweight additive glint batch (sword-tip sparkles & core flare)
  final Float32List _glowPos;
  final Int32List _glowCol;

  // Scratch buffers for transforming one sword's 24 vertices without allocations
  final Float64List camX = Float64List(24);
  final Float64List camY = Float64List(24);
  final Float64List camZ = Float64List(24);
  final Float64List scrX = Float64List(24);
  final Float64List scrY = Float64List(24);
  final Uint8List vValid = Uint8List(24);

  // Scratch buffers for a sword's 6 trail points
  final Float64List trailSx = Float64List(6);
  final Float64List trailSy = Float64List(6);
  final Float64List trailCz = Float64List(6);
  final Float64List trailPersp = Float64List(6);
  final Uint8List trailValid = Uint8List(6);

  int _triCount = 0;
  int _glowCount = 0;

  void reset() {
    _triCount = 0;
    _glowCount = 0;
  }

  /// Quantizes camera-space Z depth in [-14.0, +14.0] into [0..65535] so
  /// ascending sort draws back-to-front (smaller Z = farther from camera).
  static int _depthToKey(double depth) {
    final normalized = (depth + 14.0) * (65535.0 / 28.0);
    if (normalized <= 0.0) return 0;
    if (normalized >= 65535.0) return 65535;
    return normalized.toInt();
  }

  @pragma('vm:prefer-inline')
  void addTriangle(
    double depth,
    double x0,
    double y0,
    int c0,
    double x1,
    double y1,
    int c1,
    double x2,
    double y2,
    int c2,
  ) {
    final idx = _triCount;
    if (idx >= _capacity) return;
    final pOff = idx * 6;
    _triPos[pOff] = x0;
    _triPos[pOff + 1] = y0;
    _triPos[pOff + 2] = x1;
    _triPos[pOff + 3] = y1;
    _triPos[pOff + 4] = x2;
    _triPos[pOff + 5] = y2;
    final cOff = idx * 3;
    _triCol[cOff] = c0;
    _triCol[cOff + 1] = c1;
    _triCol[cOff + 2] = c2;
    _triKey[idx] = _depthToKey(depth);
    _triCount = idx + 1;
  }

  @pragma('vm:prefer-inline')
  void addGlowTriangle(
    double x0,
    double y0,
    int c0,
    double x1,
    double y1,
    int c1,
    double x2,
    double y2,
    int c2,
  ) {
    final idx = _glowCount;
    if (idx >= 640) return;
    final pOff = idx * 6;
    _glowPos[pOff] = x0;
    _glowPos[pOff + 1] = y0;
    _glowPos[pOff + 2] = x1;
    _glowPos[pOff + 3] = y1;
    _glowPos[pOff + 4] = x2;
    _glowPos[pOff + 5] = y2;
    final cOff = idx * 3;
    _glowCol[cOff] = c0;
    _glowCol[cOff + 1] = c1;
    _glowCol[cOff + 2] = c2;
    _glowCount = idx + 1;
  }

  void flushToCanvas(Canvas canvas, Paint meshPaint, Paint glowPaint) {
    final n = _triCount;
    if (n > 0) {
      // 2-pass 8-bit Radix Sort on 16-bit depth keys: O(N), zero allocations!
      _histLow.fillRange(0, 256, 0);
      _histHigh.fillRange(0, 256, 0);
      for (var i = 0; i < n; i++) {
        final k = _triKey[i];
        _histLow[k & 0xFF]++;
        _histHigh[(k >> 8) & 0xFF]++;
      }
      var sumLow = 0;
      var sumHigh = 0;
      for (var b = 0; b < 256; b++) {
        final cL = _histLow[b];
        _histLow[b] = sumLow;
        sumLow += cL;
        final cH = _histHigh[b];
        _histHigh[b] = sumHigh;
        sumHigh += cH;
      }
      for (var i = 0; i < n; i++) {
        final bucket = _triKey[i] & 0xFF;
        final dst = _histLow[bucket]++;
        _orderB[dst] = i;
      }
      for (var i = 0; i < n; i++) {
        final srcIdx = _orderB[i];
        final bucket = (_triKey[srcIdx] >> 8) & 0xFF;
        final dst = _histHigh[bucket]++;
        _orderA[dst] = srcIdx;
      }

      // Pack sorted triangles into contiguous vertex/color buffers.
      for (var i = 0; i < n; i++) {
        final src = _orderA[i];
        final sp = src * 6;
        final dp = i * 6;
        _sortedPos[dp] = _triPos[sp];
        _sortedPos[dp + 1] = _triPos[sp + 1];
        _sortedPos[dp + 2] = _triPos[sp + 2];
        _sortedPos[dp + 3] = _triPos[sp + 3];
        _sortedPos[dp + 4] = _triPos[sp + 4];
        _sortedPos[dp + 5] = _triPos[sp + 5];
        final sc = src * 3;
        final dc = i * 3;
        _sortedCol[dc] = _triCol[sc];
        _sortedCol[dc + 1] = _triCol[sc + 1];
        _sortedCol[dc + 2] = _triCol[sc + 2];
      }

      final vertices = ui.Vertices.raw(
        ui.VertexMode.triangles,
        Float32List.sublistView(_sortedPos, 0, n * 6),
        colors: Int32List.sublistView(_sortedCol, 0, n * 3),
      );
      // BlendMode.dst forwards the per-vertex Blinn-Phong colors directly into
      // meshPaint's srcOver compositing.
      canvas.drawVertices(vertices, ui.BlendMode.dst, meshPaint);
      vertices.dispose();
    }

    final g = _glowCount;
    if (g > 0) {
      final glowVerts = ui.Vertices.raw(
        ui.VertexMode.triangles,
        Float32List.sublistView(_glowPos, 0, g * 6),
        colors: Int32List.sublistView(_glowCol, 0, g * 3),
      );
      canvas.drawVertices(glowVerts, ui.BlendMode.dst, glowPaint);
      glowVerts.dispose();
    }
  }
}

/// Fast integer ARGB color utilities avoiding per-vertex [Color] allocations.
@pragma('vm:prefer-inline')
int _packArgb(int a, int r, int g, int b) =>
    ((a.clamp(0, 255)) << 24) |
    ((r.clamp(0, 255)) << 16) |
    ((g.clamp(0, 255)) << 8) |
    (b.clamp(0, 255));

@pragma('vm:prefer-inline')
int _lerpRgb(int c0, int c1, double t, int alpha) {
  final cl = t.clamp(0.0, 1.0);
  final r0 = (c0 >> 16) & 0xFF;
  final g0 = (c0 >> 8) & 0xFF;
  final b0 = c0 & 0xFF;
  final r1 = (c1 >> 16) & 0xFF;
  final g1 = (c1 >> 8) & 0xFF;
  final b1 = c1 & 0xFF;
  final r = (r0 + (r1 - r0) * cl).round();
  final g = (g0 + (g1 - g0) * cl).round();
  final b = (b0 + (b1 - b0) * cl).round();
  return _packArgb(alpha, r, g, b);
}

@pragma('vm:prefer-inline')
int _withAlphaArgb(int argb, int alpha) =>
    ((alpha.clamp(0, 255)) << 24) | (argb & 0x00FFFFFF);

/// Native GPU-accelerated 3D painter rendering 100 individual flying swords
/// converging from all 3D directions into an interlocking 4-tier Sword Array
/// with 3D Bagua rune rings, central Zhen-Yan crystal, volumetric sword-qi
/// trails, Blinn-Phong + Fresnel metallic lighting, and true Z-depth sorting.
class SwordArray3dPainter extends CustomPainter {
  SwordArray3dPainter({
    required Listenable repaint,
    required this.getPhase,
    required this.getAuthBlend,
    required this.getCamYaw,
    required this.getCamPitch,
    required this.tokens,
    this.stateKey = 'loading',
    this.focalYFactor = 0.5,
    this.stageRefSize,
  }) : super(repaint: repaint);

  final double Function() getPhase;
  final double Function() getAuthBlend;
  final double Function() getCamYaw;
  final double Function() getCamPitch;
  final OrbitColorTokens tokens;
  final String stateKey;

  /// Vertical focal center ratio [0..1] inside the canvas (0.5 = centered;
  /// ~0.39 for full-stage connecting overlays with HUD below).
  final double focalYFactor;

  /// Optional reference diameter (in logical pixels) controlling the projected
  /// size of the formed Sword Array independently of the outer fly-in canvas.
  final double? stageRefSize;

  final _SwordArrayRenderBuffer _buf = _SwordArrayRenderBuffer();
  final Paint _meshPaint = Paint()..isAntiAlias = true;
  final Paint _glowPaint = Paint()
    ..isAntiAlias = true
    ..blendMode = BlendMode.plus;

  static final Vec3 _keyLight = const Vec3(-0.52, 0.72, 0.85).normalized();
  static final Vec3 _rimLight = const Vec3(0.78, -0.38, 0.45).normalized();

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 1.0 || size.height <= 1.0) return;

    final cx = size.width * 0.5;
    final cy = size.height * focalYFactor;
    final refDim = (stageRefSize ?? math.min(size.width, size.height)).clamp(24.0, 420.0);
    const camDist = 6.4;
    final focal = refDim * 1.02;

    final phase = getPhase();
    final auth = getAuthBlend().clamp(0.0, 1.0);
    final formation = SwordArraySimulation.formationCompleteness(phase);
    final shockwave = SwordArraySimulation.formationShockwave(phase);

    // Subtle organic 3D camera sway combined with interactive cursor parallax
    final camYaw = getCamYaw() + 0.085 * math.sin(phase * 0.37);
    final camPitch = getCamPitch() + 0.055 * math.cos(phase * 0.29);

    final sinPitch = math.sin(camPitch);
    final cosPitch = math.cos(camPitch);
    final sinYaw = math.sin(camYaw);
    final cosYaw = math.cos(camYaw);

    @pragma('vm:prefer-inline')
    Vec3 toCamera(Vec3 w) {
      // Rotate around X (pitch), then around Y (yaw)
      final y1 = w.y * cosPitch - w.z * sinPitch;
      final z1 = w.y * sinPitch + w.z * cosPitch;
      final x2 = w.x * cosYaw + z1 * sinYaw;
      final z2 = -w.x * sinYaw + z1 * cosYaw;
      return Vec3(x2, y1, z2);
    }

    // Theme-aligned palette colors as raw ARGB ints for zero-allocation shading
    final goldArgb = tokens.accentPrimary.toARGB32();
    final goldHiArgb = tokens.accentPrimaryHover.toARGB32();
    final jadeArgb = tokens.accentSecondary.toARGB32();
    final sealArgb = tokens.seal.toARGB32();
    final obsidianArgb = tokens.surface1.toARGB32();
    final fogArgb = tokens.appBg.toARGB32();

    // Blade steel tones — luminous metallic contrast on dark obsidian stage
    const goldBladeLit = 0xFFFAF1D8;
    const goldBladeDark = 0xFF424841;
    const jadeBladeLit = 0xFFE2FBF3;
    const jadeBladeDark = 0xFF234740;
    const sealBladeLit = 0xFFFFE6DA;
    const sealBladeDark = 0xFF4D2822;
    const hiltDark = 0xFF202523;
    const whiteArgb = 0xFFFFFFFF;

    // 0. Subtle ambient 3D volumetric Zhen-Yan aura behind the formation
    final auraRadius = refDim * (0.34 + formation * 0.14);
    final auraBase = Color.lerp(tokens.accentPrimary, tokens.accentSecondary, auth * 0.60)!;
    final auraPulse = 0.09 + formation * 0.12 + 0.03 * math.sin(phase * 3.1);
    canvas.drawCircle(
      Offset(cx, cy),
      auraRadius,
      Paint()
        ..shader = ui.Gradient.radial(
          Offset(cx, cy),
          auraRadius,
          [
            auraBase.withValues(alpha: auraPulse),
            auraBase.withValues(alpha: auraPulse * 0.34),
            Colors.transparent,
          ],
          const [0.0, 0.48, 1.0],
        ),
    );

    _buf.reset();

    // 1. 3D Luminous Sword Array Rings, Octagram Bagua Sigil & Shockwave
    _emit3dArrayGeometry(
      toCamera: toCamera,
      cx: cx,
      cy: cy,
      camDist: camDist,
      focal: focal,
      phase: phase,
      auth: auth,
      formation: formation,
      shockwave: shockwave,
      goldArgb: goldArgb,
      goldHiArgb: goldHiArgb,
      jadeArgb: jadeArgb,
    );

    // 2. 3D Central Zhen-Yan (阵眼) Faceted Crystal Core
    _emitZhenYanCore(
      toCamera: toCamera,
      cx: cx,
      cy: cy,
      camDist: camDist,
      focal: focal,
      phase: phase,
      auth: auth,
      formation: formation,
      goldArgb: goldArgb,
      goldHiArgb: goldHiArgb,
      jadeArgb: jadeArgb,
      obsidianArgb: obsidianArgb,
    );

    // 3. All 100 Native 3D Flying Swords + Volumetric 3D Sword-Qi Trails
    final mesh = SwordMesh3d.jian;
    final meshVerts = mesh.vertices;
    final meshFaces = mesh.faces;
    final vertCount = meshVerts.length;
    final swords = SwordArraySimulation.swords;

    final cX = _buf.camX;
    final cY = _buf.camY;
    final cZ = _buf.camZ;
    final sX = _buf.scrX;
    final sY = _buf.scrY;
    final vOk = _buf.vValid;

    // Scale ribbon width & sparkle size smoothly with canvas dimension
    final trailWidthScale = (refDim / 180.0).clamp(0.45, 2.1);

    for (var sIdx = 0; sIdx < swords.length; sIdx++) {
      final spec = swords[sIdx];
      final pose = SwordArraySimulation.evaluatePose(
        spec,
        phase,
        authBlend: auth,
      );
      if (pose.visibility <= 0.01) continue;

      final p = pose.position;
      final rAxis = pose.right;
      final uAxis = pose.up;
      final fAxis = pose.forward;
      final sc = spec.scale;

      // Transform all 24 local 3D vertices of this sword into camera & screen space
      var anyVisible = false;
      for (var vi = 0; vi < vertCount; vi++) {
        final lv = meshVerts[vi];
        final lx = lv.x * sc;
        final ly = lv.y * sc;
        final lz = lv.z * sc;
        // World position = p + right*lx + up*ly + forward*lz
        final wx = p.x + rAxis.x * lx + uAxis.x * ly + fAxis.x * lz;
        final wy = p.y + rAxis.y * lx + uAxis.y * ly + fAxis.y * lz;
        final wz = p.z + rAxis.z * lx + uAxis.z * ly + fAxis.z * lz;

        // Camera space transform
        final y1 = wy * cosPitch - wz * sinPitch;
        final z1 = wy * sinPitch + wz * cosPitch;
        final x2 = wx * cosYaw + z1 * sinYaw;
        final z2 = -wx * sinYaw + z1 * cosYaw;

        cX[vi] = x2;
        cY[vi] = y1;
        cZ[vi] = z2;

        final dz = camDist - z2;
        if (dz <= 0.45) {
          vOk[vi] = 0;
        } else {
          final inv = focal / dz;
          final px = cx + x2 * inv;
          final py = cy - y1 * inv;
          sX[vi] = px;
          sY[vi] = py;
          vOk[vi] = 1;
          if (px >= -80.0 &&
              px <= size.width + 80.0 &&
              py >= -80.0 &&
              py <= size.height + 80.0) {
            anyVisible = true;
          }
        }
      }

      // Emit volumetric 3D sword-qi trail (always evaluate even if tip just left viewport)
      final int trailColor;
      final int bladeLit;
      final int bladeDark;
      final int guardTint;
      switch (spec.palette) {
        case SwordPaletteKind.imperialGold:
          bladeLit = auth > 0.05 ? _lerpRgb(goldBladeLit, jadeBladeLit, auth * 0.25, 255) : goldBladeLit;
          bladeDark = goldBladeDark;
          guardTint = _lerpRgb(goldArgb, goldHiArgb, 0.28, 255);
          trailColor = _lerpRgb(goldArgb, jadeArgb, auth * 0.35, 255);
        case SwordPaletteKind.celadonJade:
          bladeLit = jadeBladeLit;
          bladeDark = jadeBladeDark;
          guardTint = _lerpRgb(goldArgb, jadeArgb, 0.45, 255);
          trailColor = jadeArgb;
        case SwordPaletteKind.crimsonSeal:
          bladeLit = sealBladeLit;
          bladeDark = sealBladeDark;
          guardTint = _lerpRgb(goldArgb, sealArgb, 0.42, 255);
          trailColor = _lerpRgb(goldArgb, sealArgb, 0.55, 255);
      }

      _emitSwordTrail(
        spec: spec,
        pose: pose,
        phase: phase,
        auth: auth,
        toCamera: toCamera,
        cx: cx,
        cy: cy,
        camDist: camDist,
        focal: focal,
        trailColor: trailColor,
        trailWidthScale: trailWidthScale,
      );

      if (!anyVisible) continue;

      // Distance atmospheric factor: background swords gently recede into ink depth
      final centerCamZ = (cZ[0] + cZ[10]) * 0.5;
      final depthNorm = ((centerCamZ + 3.6) / 6.8).clamp(0.0, 1.0);
      final fogMix = (1.0 - depthNorm) * 0.42;
      final swordAlpha = (pose.visibility * (0.58 + depthNorm * 0.42) * 255.0).round().clamp(0, 255);
      if (swordAlpha <= 4) continue;

      // Emit front-facing 3D triangles with perspective backface culling & Blinn-Phong
      for (var fi = 0; fi < meshFaces.length; fi++) {
        final face = meshFaces[fi];
        final ia = face.a;
        final ib = face.b;
        final ic = face.c;
        if (vOk[ia] == 0 || vOk[ib] == 0 || vOk[ic] == 0) continue;

        final ax = cX[ia];
        final ay = cY[ia];
        final az = cZ[ia];
        final e1x = cX[ib] - ax;
        final e1y = cY[ib] - ay;
        final e1z = cZ[ib] - az;
        final e2x = cX[ic] - ax;
        final e2y = cY[ic] - ay;
        final e2z = cZ[ic] - az;

        // Outward face normal in camera space
        var nx = e1y * e2z - e1z * e2y;
        var ny = e1z * e2x - e1x * e2z;
        var nz = e1x * e2y - e1y * e2x;

        // Perspective backface cull against camera at (0, 0, camDist)
        final vx = -ax;
        final vy = -ay;
        final vz = camDist - az;
        final ndotv = nx * vx + ny * vy + nz * vz;
        if (ndotv <= 0.0) continue;

        final nLenSq = nx * nx + ny * ny + nz * nz;
        if (nLenSq <= 1e-12) continue;
        final invNLen = 1.0 / math.sqrt(nLenSq);
        nx *= invNLen;
        ny *= invNLen;
        nz *= invNLen;

        final vLen = math.sqrt(vx * vx + vy * vy + vz * vz);
        final invV = vLen > 1e-9 ? 1.0 / vLen : 1.0;
        final vnx = vx * invV;
        final vny = vy * invV;
        final vnz = vz * invV;

        final diff = (nx * _keyLight.x + ny * _keyLight.y + nz * _keyLight.z).clamp(0.0, 1.0);
        final rim = (nx * _rimLight.x + ny * _rimLight.y + nz * _rimLight.z).clamp(0.0, 1.0);

        // Blinn-Phong halfway vector H = normalize(L + V)
        var hx = _keyLight.x + vnx;
        var hy = _keyLight.y + vny;
        var hz = _keyLight.z + vnz;
        final hLen = math.sqrt(hx * hx + hy * hy + hz * hz);
        final invH = hLen > 1e-9 ? 1.0 / hLen : 1.0;
        hx *= invH;
        hy *= invH;
        hz *= invH;
        final ndh = (nx * hx + ny * hy + nz * hz).clamp(0.0, 1.0);
        // Fast high-exponent metallic specular (ndh^16)
        final ndh2 = ndh * ndh;
        final ndh4 = ndh2 * ndh2;
        final ndh8 = ndh4 * ndh4;
        final spec = ndh8 * ndh8;

        final facing = (nx * vnx + ny * vny + nz * vnz).clamp(0.0, 1.0);
        final fresnel = (1.0 - facing) * (1.0 - facing);

        int baseCol;
        switch (face.material) {
          case SwordPartMaterial.blade:
            baseCol = _lerpRgb(bladeDark, bladeLit, 0.34 + diff * 0.66, 255);
            if (rim > 0.05) {
              baseCol = _lerpRgb(baseCol, jadeArgb, rim * (0.28 + auth * 0.22), 255);
            }
            if (fresnel > 0.06) {
              baseCol = _lerpRgb(baseCol, trailColor, fresnel * 0.48, 255);
            }
            if (spec > 0.02) {
              baseCol = _lerpRgb(baseCol, whiteArgb, (spec * 0.94).clamp(0.0, 0.96), 255);
            }
          case SwordPartMaterial.guard:
            baseCol = _lerpRgb(obsidianArgb, guardTint, 0.48 + diff * 0.52, 255);
            if (spec > 0.02) {
              baseCol = _lerpRgb(baseCol, goldHiArgb, (spec * 0.88).clamp(0.0, 0.92), 255);
            }
          case SwordPartMaterial.hilt:
            baseCol = _lerpRgb(hiltDark, guardTint, 0.24 + diff * 0.38, 255);
        }

        if (fogMix > 0.01) {
          baseCol = _lerpRgb(baseCol, fogArgb, fogMix * 0.85, 255);
        }

        // Tip (0) and central spine ridge (2, 6) catch cold sword-edge brilliance (剑锋寒芒)
        final tipHighlight = face.material == SwordPartMaterial.blade
            ? _lerpRgb(baseCol, whiteArgb, 0.52, swordAlpha)
            : _withAlphaArgb(baseCol, swordAlpha);
        final ridgeHighlight = face.material == SwordPartMaterial.blade
            ? _lerpRgb(baseCol, whiteArgb, 0.24, swordAlpha)
            : _withAlphaArgb(baseCol, swordAlpha);
        final vertCol = _withAlphaArgb(baseCol, swordAlpha);
        final c0 = ia == 0 ? tipHighlight : ((ia == 2 || ia == 6) ? ridgeHighlight : vertCol);
        final c1 = ib == 0 ? tipHighlight : ((ib == 2 || ib == 6) ? ridgeHighlight : vertCol);
        final c2 = ic == 0 ? tipHighlight : ((ic == 2 || ic == 6) ? ridgeHighlight : vertCol);

        final triDepth = (az + cZ[ib] + cZ[ic]) * (1.0 / 3.0);
        _buf.addTriangle(
          triDepth,
          sX[ia],
          sY[ia],
          c0,
          sX[ib],
          sY[ib],
          c1,
          sX[ic],
          sY[ic],
          c2,
        );
      }

      // Subtle additive star-glint on the sword tip of foreground / hero swords
      if (vOk[0] == 1 && (spec.tier == 0 || (depthNorm > 0.54 && spec.index.isEven))) {
        final glintAlpha = ((pose.visibility * (0.28 + pose.flightIntensity * 0.34) * depthNorm) * 255.0)
            .round()
            .clamp(0, 175);
        if (glintAlpha > 14) {
          final rSpark = (2.1 + (spec.tier == 0 ? 1.1 : 0.0)) * trailWidthScale * (0.65 + depthNorm * 0.55);
          _emitAdditiveStar(
            sX[0],
            sY[0],
            rSpark,
            _withAlphaArgb(spec.palette == SwordPaletteKind.celadonJade ? jadeArgb : goldHiArgb, glintAlpha),
          );
        }
      }
    }

    // 4. Flush entire depth-sorted 3D world + additive sword-qi glints to GPU
    _buf.flushToCanvas(canvas, _meshPaint, _glowPaint);
  }

  void _emitSwordTrail({
    required SwordSpec spec,
    required SwordPose3d pose,
    required double phase,
    required double auth,
    required Vec3 Function(Vec3) toCamera,
    required double cx,
    required double cy,
    required double camDist,
    required double focal,
    required int trailColor,
    required double trailWidthScale,
  }) {
    const samples = 6;
    // Fast streak during fly-in/scatter, graceful compact wake in formation
    final span = 0.11 + pose.flightIntensity * 0.25;
    final tSx = _buf.trailSx;
    final tSy = _buf.trailSy;
    final tCz = _buf.trailCz;
    final tPr = _buf.trailPersp;
    final tOk = _buf.trailValid;

    // Anchor head of trail right at the pommel so sleek sword-qi flows behind the blade
    final pommelOffset = pose.forward * (-0.40 * spec.scale);
    for (var k = 0; k < samples; k++) {
      final frac = k / (samples - 1);
      final worldPt = k == 0
          ? pose.position + pommelOffset
          : SwordArraySimulation.sampleTrailPoint(spec, phase, frac * span, auth) +
              pommelOffset * (1.0 - frac * 0.55);
      final cp = toCamera(worldPt);
      final dz = camDist - cp.z;
      if (dz <= 0.45) {
        tOk[k] = 0;
      } else {
        final inv = focal / dz;
        tSx[k] = cx + cp.x * inv;
        tSy[k] = cy - cp.y * inv;
        tCz[k] = cp.z;
        tPr[k] = camDist / dz;
        tOk[k] = 1;
      }
    }

    // Sleek, luminous tapered sword-qi ribbon (sharp wisp rather than blocky stroke)
    final baseHalfW = (0.42 + pose.flightIntensity * 0.68) *
        (0.68 + spec.scale * 0.45) *
        trailWidthScale;
    final maxAlpha = (pose.visibility * (0.18 + pose.flightIntensity * 0.44)).clamp(0.0, 0.68);
    if (maxAlpha <= 0.02) return;

    final brightHeadColor = _lerpRgb(trailColor, 0xFFFFFFFF, 0.38, 255);

    for (var k = 0; k < samples - 1; k++) {
      if (tOk[k] == 0 || tOk[k + 1] == 0) continue;
      final x0 = tSx[k];
      final y0 = tSy[k];
      final x1 = tSx[k + 1];
      final y1 = tSy[k + 1];
      final dx = x1 - x0;
      final dy = y1 - y0;
      final segLenSq = dx * dx + dy * dy;
      if (segLenSq < 0.15) continue;
      final invLen = 1.0 / math.sqrt(segLenSq);
      final px = -dy * invLen;
      final py = dx * invLen;

      final f0 = k / (samples - 1);
      final f1 = (k + 1) / (samples - 1);
      final w0 = baseHalfW * (1.0 - f0 * 0.94) * tPr[k];
      final w1 = baseHalfW * (1.0 - f1 * 0.94) * tPr[k + 1];

      final midZ = (tCz[k] + tCz[k + 1]) * 0.5 - 0.04;
      final depthBoost = (0.45 + ((midZ + 3.5) / 7.0).clamp(0.0, 1.0) * 0.55);
      final a0 = ((1.0 - f0) * (1.0 - f0) * maxAlpha * depthBoost * 255.0).round().clamp(0, 255);
      final a1 = ((1.0 - f1) * (1.0 - f1) * maxAlpha * depthBoost * 255.0).round().clamp(0, 255);
      if (a0 <= 2 && a1 <= 2) continue;

      final c0 = _withAlphaArgb(k == 0 ? brightHeadColor : trailColor, a0);
      final c1 = _withAlphaArgb(trailColor, a1);

      final ax0 = x0 + px * w0;
      final ay0 = y0 + py * w0;
      final bx0 = x0 - px * w0;
      final by0 = y0 - py * w0;
      final ax1 = x1 + px * w1;
      final ay1 = y1 + py * w1;
      final bx1 = x1 - px * w1;
      final by1 = y1 - py * w1;

      _buf.addTriangle(midZ, ax0, ay0, c0, bx0, by0, c0, ax1, ay1, c1);
      _buf.addTriangle(midZ, bx0, by0, c0, bx1, by1, c1, ax1, ay1, c1);
    }
  }

  void _emit3dArrayGeometry({
    required Vec3 Function(Vec3) toCamera,
    required double cx,
    required double cy,
    required double camDist,
    required double focal,
    required double phase,
    required double auth,
    required double formation,
    required double shockwave,
    required int goldArgb,
    required int goldHiArgb,
    required int jadeArgb,
  }) {
    final arrayAlpha = (0.14 + formation * 0.86).clamp(0.0, 1.0);
    final precY = 0.16 * math.sin(phase * 0.42);
    final tighten = 1.0 - auth * 0.075;
    final primaryCol = _lerpRgb(goldArgb, jadeArgb, auth * 0.35, 255);
    final secondaryCol = _lerpRgb(jadeArgb, goldHiArgb, 0.25, 255);

    void emitPlaneRibbonSegment(
      Vec3 localA,
      Vec3 localB,
      double halfWidth,
      int colorRgb,
      double alphaScale, {
      double tiltX = SwordArraySimulation.primaryTiltX,
      double tiltY = 0.0,
      double tiltZ = SwordArraySimulation.primaryTiltZ,
    }) {
      final wa = Vec3.rotateEuler(localA, tiltX, tiltY, tiltZ);
      final wb = Vec3.rotateEuler(localB, tiltX, tiltY, tiltZ);
      final ca = toCamera(wa);
      final cb = toCamera(wb);
      final dza = camDist - ca.z;
      final dzb = camDist - cb.z;
      if (dza <= 0.5 || dzb <= 0.5) return;

      final invA = focal / dza;
      final invB = focal / dzb;
      final x0 = cx + ca.x * invA;
      final y0 = cy - ca.y * invA;
      final x1 = cx + cb.x * invB;
      final y1 = cy - cb.y * invB;
      final dx = x1 - x0;
      final dy = y1 - y0;
      final lenSq = dx * dx + dy * dy;
      if (lenSq < 0.04) return;
      final invL = 1.0 / math.sqrt(lenSq);
      final px = -dy * invL;
      final py = dx * invL;

      final midZ = (ca.z + cb.z) * 0.5;
      final depthFactor = (0.35 + ((midZ + 3.0) / 6.0).clamp(0.0, 1.0) * 0.65);
      final a = (alphaScale * depthFactor * 255.0).round().clamp(0, 255);
      if (a <= 3) return;
      final col = _withAlphaArgb(colorRgb, a);

      final hwA = halfWidth * (camDist / dza);
      final hwB = halfWidth * (camDist / dzb);

      _buf.addTriangle(
        midZ,
        x0 + px * hwA,
        y0 + py * hwA,
        col,
        x0 - px * hwA,
        y0 - py * hwA,
        col,
        x1 + px * hwB,
        y1 + py * hwB,
        col,
      );
      _buf.addTriangle(
        midZ,
        x0 - px * hwA,
        y0 - py * hwA,
        col,
        x1 - px * hwB,
        y1 - py * hwB,
        col,
        x1 + px * hwB,
        y1 + py * hwB,
        col,
      );
    }

    // Concentric 3D Sword Array Circles on the primary plane
    const ringSegs = 40;
    final rings = [
      (r: 0.68 * tighten, w: 0.72, alpha: 0.42 * arrayAlpha, col: goldHiArgb, spin: phase * 0.45, dashed: false),
      (r: 1.42 * tighten, w: 0.90, alpha: 0.38 * arrayAlpha, col: primaryCol, spin: -phase * 0.28, dashed: false),
      (r: 2.18 * tighten, w: 0.65, alpha: 0.24 * arrayAlpha, col: secondaryCol, spin: phase * 0.18, dashed: true),
    ];

    for (final ring in rings) {
      for (var i = 0; i < ringSegs; i++) {
        if (ring.dashed && i.isOdd) continue;
        final a0 = (i / ringSegs) * math.pi * 2.0 + ring.spin;
        final a1 = ((i + 1) / ringSegs) * math.pi * 2.0 + ring.spin;
        emitPlaneRibbonSegment(
          Vec3(math.cos(a0) * ring.r, math.sin(a0) * ring.r, 0.0),
          Vec3(math.cos(a1) * ring.r, math.sin(a1) * ring.r, 0.0),
          ring.w,
          ring.col,
          ring.alpha,
          tiltY: precY,
        );
      }
    }

    // Counter-inclined Jade orbital guide circle (aligned with Tier 2's 36 jade swords)
    final jadePrecY = -0.22 * math.sin(phase * 0.36);
    const jadeSegs = 36;
    final jadeR = 2.04 * tighten;
    for (var i = 0; i < jadeSegs; i++) {
      if (i % 3 == 2) continue;
      final a0 = (i / jadeSegs) * math.pi * 2.0 - phase * 0.24;
      final a1 = ((i + 1) / jadeSegs) * math.pi * 2.0 - phase * 0.24;
      emitPlaneRibbonSegment(
        Vec3(math.cos(a0) * jadeR, math.sin(a0) * jadeR, 0.0),
        Vec3(math.cos(a1) * jadeR, math.sin(a1) * jadeR, 0.0),
        0.65,
        jadeArgb,
        0.26 * arrayAlpha,
        tiltX: SwordArraySimulation.jadeTiltX,
        tiltY: jadePrecY,
        tiltZ: SwordArraySimulation.jadeTiltZ,
      );
    }

    // Outer armillary golden guide arc (aligned with Tier 3's celestial escort ring)
    final escortPrecY = 0.20 * math.cos(phase * 0.32);
    const escortSegs = 32;
    final escortR = 2.38 * tighten;
    for (var i = 0; i < escortSegs; i++) {
      if (i.isOdd) continue;
      final a0 = (i / escortSegs) * math.pi * 2.0 + phase * 0.20;
      final a1 = ((i + 1) / escortSegs) * math.pi * 2.0 + phase * 0.20;
      emitPlaneRibbonSegment(
        Vec3(math.cos(a0) * escortR, math.sin(a0) * escortR, 0.0),
        Vec3(math.cos(a1) * escortR, math.sin(a1) * escortR, 0.0),
        0.58,
        goldArgb,
        0.22 * arrayAlpha,
        tiltX: SwordArraySimulation.escortTiltX,
        tiltY: escortPrecY,
        tiltZ: SwordArraySimulation.escortTiltZ,
      );
    }

    // Interlocking 3D Octagram / Bagua Sword-Array Sigil (八卦阵纹)
    if (formation > 0.05) {
      final sigilAlpha = 0.42 * formation;
      final sigilR = 1.18 * tighten;
      final sigilSpin = phase * 0.26;
      for (var sq = 0; sq < 2; sq++) {
        final offset = sq * (math.pi * 0.25) + sigilSpin;
        final col = sq == 0 ? goldArgb : jadeArgb;
        for (var k = 0; k < 4; k++) {
          final a0 = offset + k * (math.pi * 0.5);
          final a1 = offset + (k + 1) * (math.pi * 0.5);
          emitPlaneRibbonSegment(
            Vec3(math.cos(a0) * sigilR, math.sin(a0) * sigilR, 0.0),
            Vec3(math.cos(a1) * sigilR, math.sin(a1) * sigilR, 0.0),
            0.70,
            col,
            sigilAlpha,
            tiltY: precY,
          );
        }
      }

      // 8 cardinal Bagua compass ticks connecting inner and outer formation circles
      for (var k = 0; k < 8; k++) {
        final a = sigilSpin + k * (math.pi * 0.25);
        final c = math.cos(a);
        final s = math.sin(a);
        emitPlaneRibbonSegment(
          Vec3(c * 0.72 * tighten, s * 0.72 * tighten, 0.0),
          Vec3(c * 1.42 * tighten, s * 1.42 * tighten, 0.0),
          0.55,
          k.isEven ? goldHiArgb : jadeArgb,
          0.26 * formation,
          tiltY: precY,
        );
      }
    }

    // Expanding 3D golden-jade formation-completion shockwave ring (阵成光环)
    if (shockwave >= 0.0 && shockwave <= 1.0) {
      final inv = 1.0 - shockwave;
      final ease = 1.0 - inv * inv * inv;
      final waveR = (0.35 + ease * 2.85) * tighten;
      final waveAlpha = (1.0 - shockwave) * (1.0 - shockwave) * 0.78;
      final waveCol = _lerpRgb(goldHiArgb, jadeArgb, shockwave * 0.65, 255);
      const waveSegs = 32;
      for (var i = 0; i < waveSegs; i++) {
        final a0 = (i / waveSegs) * math.pi * 2.0;
        final a1 = ((i + 1) / waveSegs) * math.pi * 2.0;
        emitPlaneRibbonSegment(
          Vec3(math.cos(a0) * waveR, math.sin(a0) * waveR, 0.0),
          Vec3(math.cos(a1) * waveR, math.sin(a1) * waveR, 0.0),
          1.6 * (1.0 - shockwave * 0.5),
          waveCol,
          waveAlpha,
          tiltY: precY,
        );
      }
    }
  }

  void _emitZhenYanCore({
    required Vec3 Function(Vec3) toCamera,
    required double cx,
    required double cy,
    required double camDist,
    required double focal,
    required double phase,
    required double auth,
    required double formation,
    required int goldArgb,
    required int goldHiArgb,
    required int jadeArgb,
    required int obsidianArgb,
  }) {
    final mesh = SwordMesh3d.zhenYanCore;
    final verts = mesh.vertices;
    final pulse = (0.72 + formation * 0.34 + 0.06 * math.sin(phase * 3.4));
    final coreTint = _lerpRgb(goldArgb, jadeArgb, 0.25 + auth * 0.55, 255);

    final cX = _buf.camX;
    final cY = _buf.camY;
    final cZ = _buf.camZ;
    final sX = _buf.scrX;
    final sY = _buf.scrY;

    for (var i = 0; i < verts.length; i++) {
      final w = Vec3.rotateEuler(
        verts[i] * pulse,
        0.35 + 0.22 * math.sin(phase * 0.9),
        phase * 1.35,
        -0.18,
      );
      final cp = toCamera(w);
      cX[i] = cp.x;
      cY[i] = cp.y;
      cZ[i] = cp.z;
      final inv = focal / (camDist - cp.z).clamp(0.6, 16.0);
      sX[i] = cx + cp.x * inv;
      sY[i] = cy - cp.y * inv;
    }

    final alpha = ((0.68 + formation * 0.28) * 255.0).round().clamp(0, 255);
    for (final f in mesh.faces) {
      final ax = cX[f.a];
      final ay = cY[f.a];
      final az = cZ[f.a];
      final e1x = cX[f.b] - ax;
      final e1y = cY[f.b] - ay;
      final e1z = cZ[f.b] - az;
      final e2x = cX[f.c] - ax;
      final e2y = cY[f.c] - ay;
      final e2z = cZ[f.c] - az;

      var nx = e1y * e2z - e1z * e2y;
      var ny = e1z * e2x - e1x * e2z;
      var nz = e1x * e2y - e1y * e2x;
      if (nx * (-ax) + ny * (-ay) + nz * (camDist - az) <= 0.0) continue;

      final nLen = math.sqrt(nx * nx + ny * ny + nz * nz);
      if (nLen <= 1e-9) continue;
      nx /= nLen;
      ny /= nLen;
      nz /= nLen;

      final diff = (nx * _keyLight.x + ny * _keyLight.y + nz * _keyLight.z).clamp(0.0, 1.0);
      final rim = (nx * _rimLight.x + ny * _rimLight.y + nz * _rimLight.z).clamp(0.0, 1.0);
      var col = _lerpRgb(obsidianArgb, coreTint, 0.36 + diff * 0.64, 255);
      col = _lerpRgb(col, goldHiArgb, (rim * 0.40 + diff * 0.25).clamp(0.0, 0.85), 255);
      final apexCol = _lerpRgb(col, 0xFFFFFFFF, 0.55, alpha);
      final sideCol = _withAlphaArgb(col, alpha);

      _buf.addTriangle(
        (az + cZ[f.b] + cZ[f.c]) * (1.0 / 3.0),
        sX[f.a],
        sY[f.a],
        (f.a == 0 || f.a == 1) ? apexCol : sideCol,
        sX[f.b],
        sY[f.b],
        (f.b == 0 || f.b == 1) ? apexCol : sideCol,
        sX[f.c],
        sY[f.c],
        (f.c == 0 || f.c == 1) ? apexCol : sideCol,
      );
    }

    // Subtle additive starburst flare right at the Zhen-Yan heart
    final centerCam = toCamera(Vec3.zero);
    final inv0 = focal / (camDist - centerCam.z).clamp(0.6, 16.0);
    final sx0 = cx + centerCam.x * inv0;
    final sy0 = cy - centerCam.y * inv0;
    final flareR = (focal / camDist) * (0.28 + formation * 0.22);
    final flareAlpha = ((0.22 + formation * 0.34) * 255.0).round().clamp(0, 190);
    _emitAdditiveStar(sx0, sy0, flareR, _withAlphaArgb(coreTint, flareAlpha));
  }

  /// Emits a sleek 4-pointed additive diamond glint (2 triangles, zero allocations).
  void _emitAdditiveStar(double x, double y, double r, int centerColor) {
    final thin = r * 0.22;
    final edgeCol = _withAlphaArgb(centerColor, 0);
    // Horizontal diamond bar (2 tris)
    _buf.addGlowTriangle(x - r, y, edgeCol, x, y - thin, centerColor, x + r, y, edgeCol);
    _buf.addGlowTriangle(x - r, y, edgeCol, x + r, y, edgeCol, x, y + thin, centerColor);
    // Vertical diamond bar (2 tris)
    _buf.addGlowTriangle(x, y - r, edgeCol, x + thin, y, centerColor, x, y + r, edgeCol);
    _buf.addGlowTriangle(x, y - r, edgeCol, x, y + r, edgeCol, x - thin, y, centerColor);
  }

  @override
  bool shouldRepaint(covariant SwordArray3dPainter oldDelegate) =>
      oldDelegate.tokens != tokens ||
      oldDelegate.stateKey != stateKey ||
      oldDelegate.focalYFactor != focalYFactor ||
      oldDelegate.stageRefSize != stageRefSize;
}

/// Reusable centered native 3D 100-Flying-Swords Sword Array loading indicator
/// used globally across startup, SFTP directories, file previews, command
/// handbook, and async panels.
class SwordArray3dLoadingIndicator extends StatefulWidget {
  const SwordArray3dLoadingIndicator({
    super.key,
    this.size = 112,
    this.label,
    this.accentPulse = true,
  });

  final double size;
  final String? label;
  final bool accentPulse;

  @override
  State<SwordArray3dLoadingIndicator> createState() =>
      _SwordArray3dLoadingIndicatorState();
}

class _SwordArray3dLoadingIndicatorState
    extends State<SwordArray3dLoadingIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ticker;
  double _phase = kSwordArrayInitialPhase;
  Duration? _lastElapsed;
  bool _reduced = false;

  @override
  void initState() {
    super.initState();
    _ticker = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 12),
    )..addListener(_onTick);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextReduced = OrbitMotion.reduced(context);
    if (nextReduced != _reduced || (!_ticker.isAnimating && !nextReduced)) {
      _reduced = nextReduced;
      if (_reduced) {
        _ticker.stop();
        _lastElapsed = null;
        _phase = kSwordArrayReducedMotionPhase;
      } else if (!_ticker.isAnimating) {
        _lastElapsed = null;
        _ticker.repeat();
      }
    }
  }

  @override
  void dispose() {
    _ticker.removeListener(_onTick);
    _ticker.dispose();
    super.dispose();
  }

  void _onTick() {
    final elapsed = _ticker.lastElapsedDuration;
    final dt = _lastElapsed == null || elapsed == null
        ? 0.016
        : ((elapsed - _lastElapsed!).inMicroseconds / 1e6).clamp(0.0, 0.05);
    _lastElapsed = elapsed;
    final speed = widget.accentPulse ? 1.15 : 1.0;
    _phase += dt * speed;
    if (_phase > kSwordArrayCycleSeconds * 1000.0) {
      _phase %= kSwordArrayCycleSeconds;
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          width: widget.size,
          height: widget.size,
          child: ClipRect(
            child: RepaintBoundary(
              child: CustomPaint(
                painter: SwordArray3dPainter(
                  repaint: _ticker,
                  getPhase: () => _phase,
                  getAuthBlend: () => widget.accentPulse ? 0.65 : 0.0,
                  getCamYaw: () => 0.08,
                  getCamPitch: () => -0.06,
                  stateKey: widget.accentPulse ? 'initializing' : 'connecting',
                  tokens: c,
                ),
              ),
            ),
          ),
        ),
        if (widget.label != null && widget.label!.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text(
            widget.label!,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: c.textSecondary,
              fontSize: 12,
              fontFamily: 'JetBrains Mono',
            ),
          ),
        ],
      ],
    );
  }
}

/// Compact native 3D miniature flying-sword array indicator (11–18px) for tab
/// strips, pane headers, SFTP headers, and action buttons.
class SwordArrayMini3dIndicator extends StatefulWidget {
  const SwordArrayMini3dIndicator({
    super.key,
    this.size = 12,
    this.authenticating = false,
    this.color,
    this.coreColor,
  });

  final double size;
  final bool authenticating;
  final Color? color;
  final Color? coreColor;

  @override
  State<SwordArrayMini3dIndicator> createState() =>
      _SwordArrayMini3dIndicatorState();
}

class _SwordArrayMini3dIndicatorState extends State<SwordArrayMini3dIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  bool _reduced = false;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1650),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextReduced = OrbitMotion.reduced(context);
    if (nextReduced != _reduced || (!_ctrl.isAnimating && !nextReduced)) {
      _reduced = nextReduced;
      if (_reduced) {
        _ctrl.stop();
        _ctrl.value = 0.25;
      } else if (!_ctrl.isAnimating) {
        _ctrl.repeat();
      }
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.orbit;
    final bladeColor =
        widget.color ?? (widget.authenticating ? c.accentSecondary : c.accentPrimary);
    final coreColor = widget.coreColor ??
        (widget.authenticating ? c.accentPrimaryHover : c.accentSecondary);

    return SizedBox(
      width: widget.size,
      height: widget.size,
      child: RepaintBoundary(
        child: CustomPaint(
          painter: _MiniSwordArray3dPainter(
            repaint: _ctrl,
            getProgress: () => _ctrl.value,
            color: bladeColor,
            coreColor: coreColor,
          ),
        ),
      ),
    );
  }
}

class _MiniSwordArray3dPainter extends CustomPainter {
  _MiniSwordArray3dPainter({
    required Listenable repaint,
    required this.getProgress,
    required this.color,
    required this.coreColor,
  }) : super(repaint: repaint);

  final double Function() getProgress;
  final Color color;
  final Color coreColor;

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width * 0.5;
    final cy = size.height * 0.5;
    final radius = math.min(cx, cy) * 0.86;
    final angle = getProgress() * math.pi * 2.0;

    // Project a true 3D tilted ring of 8 miniature flying sword blades with
    // authentic front/back Z-depth occlusion around the central Zhen-Yan seal.
    const bladeCount = 8;
    const tiltX = 0.88;
    final cosTx = math.cos(tiltX);
    final sinTx = math.sin(tiltX);
    final cosSy = math.cos(angle * 0.5);
    final sinSy = math.sin(angle * 0.5);

    (double x, double y, double z) project(double lx, double ly, double lz) {
      final y1 = ly * cosTx - lz * sinTx;
      final z1 = ly * sinTx + lz * cosTx;
      final x2 = lx * cosSy + z1 * sinSy;
      final z2 = -lx * sinSy + z1 * cosSy;
      final persp = 3.2 / (3.2 - z2);
      return (cx + x2 * radius * persp, cy - y1 * radius * persp, z2);
    }

    final backBlades = <(Offset tip, Offset left, Offset right, Offset hilt)>[];
    final frontBlades = <(Offset tip, Offset left, Offset right, Offset hilt)>[];

    for (var i = 0; i < bladeCount; i++) {
      final theta = (i / bladeCount) * math.pi * 2.0 + angle;
      final ct = math.cos(theta);
      final st = math.sin(theta);
      // Tangential flying miniature sword pointing along orbital sweep
      final tx = -st;
      final ty = ct;
      final pTip = project(ct * 0.96 + tx * 0.38, st * 0.96 + ty * 0.38, 0.0);
      final pLeft = project(ct * 1.12 - tx * 0.14, st * 1.12 - ty * 0.14, 0.0);
      final pRight = project(ct * 0.80 - tx * 0.14, st * 0.80 - ty * 0.14, 0.0);
      final pHilt = project(ct * 0.96 - tx * 0.34, st * 0.96 - ty * 0.34, 0.0);
      final midZ = (pTip.$3 + pHilt.$3) * 0.5;
      final item = (
        Offset(pTip.$1, pTip.$2),
        Offset(pLeft.$1, pLeft.$2),
        Offset(pRight.$1, pRight.$2),
        Offset(pHilt.$1, pHilt.$2),
      );
      if (midZ <= 0) {
        backBlades.add(item);
      } else {
        frontBlades.add(item);
      }
    }

    final backPaint = Paint()
      ..style = PaintingStyle.fill
      ..color = color.withValues(alpha: 0.44);
    final frontPaint = Paint()
      ..style = PaintingStyle.fill
      ..color = color.withValues(alpha: 0.96);

    void drawMiniBlade((Offset, Offset, Offset, Offset) b, Paint paint) {
      final path = Path()
        ..moveTo(b.$1.dx, b.$1.dy)
        ..lineTo(b.$2.dx, b.$2.dy)
        ..lineTo(b.$4.dx, b.$4.dy)
        ..lineTo(b.$3.dx, b.$3.dy)
        ..close();
      canvas.drawPath(path, paint);
    }

    for (final b in backBlades) {
      drawMiniBlade(b, backPaint);
    }

    // Central 3D Zhen-Yan diamond core
    final coreR = radius * 0.34;
    final corePath = Path()
      ..moveTo(cx, cy - coreR * 1.15)
      ..lineTo(cx + coreR * 0.85, cy)
      ..lineTo(cx, cy + coreR * 1.15)
      ..lineTo(cx - coreR * 0.85, cy)
      ..close();
    canvas.drawPath(corePath, Paint()..color = coreColor.withValues(alpha: 0.95));

    // Front miniature swords occluding the core
    for (final b in frontBlades) {
      drawMiniBlade(b, frontPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _MiniSwordArray3dPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.coreColor != coreColor;
}
