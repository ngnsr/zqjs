// SPDX-License-Identifier: Apache-2.0
// Classic benchmark: OOP vector/sphere/plane raytracer (clean-room).
// Exercises short-lived Vec3/Rgb/Hit allocations, polymorphic shape intersection,
// shadows, Blinn-Phong diffuse/specular shading, and recursive reflections.
const _print = typeof print === "function" ? print : console.log;

class Vec3 {
  constructor(x, y, z) {
    this.x = x;
    this.y = y;
    this.z = z;
  }

  plus(o) {
    return new Vec3(this.x + o.x, this.y + o.y, this.z + o.z);
  }

  minus(o) {
    return new Vec3(this.x - o.x, this.y - o.y, this.z - o.z);
  }

  mul(k) {
    return new Vec3(this.x * k, this.y * k, this.z * k);
  }

  dot(o) {
    return this.x * o.x + this.y * o.y + this.z * o.z;
  }

  mag() {
    return Math.sqrt(this.x * this.x + this.y * this.y + this.z * this.z);
  }

  unit() {
    const inv = 1.0 / this.mag();
    return new Vec3(this.x * inv, this.y * inv, this.z * inv);
  }

  bounce(n) {
    const k = 2.0 * this.dot(n);
    return new Vec3(this.x - n.x * k, this.y - n.y * k, this.z - n.z * k);
  }
}

class Rgb {
  constructor(r, g, b) {
    this.r = r;
    this.g = g;
    this.b = b;
  }

  plus(o) {
    return new Rgb(this.r + o.r, this.g + o.g, this.b + o.b);
  }

  mul(k) {
    return new Rgb(this.r * k, this.g * k, this.b * k);
  }

  tint(o) {
    return new Rgb(this.r * o.r, this.g * o.g, this.b * o.b);
  }

  pack() {
    const cr = this.r <= 0 ? 0 : this.r >= 1 ? 255 : (this.r * 255) | 0;
    const cg = this.g <= 0 ? 0 : this.g >= 1 ? 255 : (this.g * 255) | 0;
    const cb = this.b <= 0 ? 0 : this.b >= 1 ? 255 : (this.b * 255) | 0;
    return (cr << 16) | (cg << 8) | cb;
  }
}

class Surface {
  constructor(albedo, ambient, diffuse, specular, mirror, tiled) {
    this.albedo = albedo;
    this.ambient = ambient;
    this.diffuse = diffuse;
    this.specular = specular;
    this.mirror = mirror;
    this.tiled = tiled;
  }

  sample(pt) {
    if (!this.tiled) return this.albedo;
    const gx = Math.floor(pt.x * 0.5) | 0;
    const gz = Math.floor(pt.z * 0.5) | 0;
    return ((gx + gz) & 1) === 0 ? this.albedo : new Rgb(0.14, 0.14, 0.17);
  }
}

class Ray {
  constructor(origin, dir) {
    this.origin = origin;
    this.dir = dir;
  }
}

class Intersection {
  constructor(dist, point, normal, surface) {
    this.dist = dist;
    this.point = point;
    this.normal = normal;
    this.surface = surface;
  }
}

class Geometry {
  constructor(surface) {
    this.surface = surface;
  }
}

class Sphere extends Geometry {
  constructor(center, radius, surface) {
    super(surface);
    this.center = center;
    this.radius = radius;
    this.invRadius = 1.0 / radius;
    this.rSq = radius * radius;
  }

  hit(ray) {
    const oc = ray.origin.minus(this.center);
    const b = oc.dot(ray.dir);
    const c = oc.dot(oc) - this.rSq;
    const disc = b * b - c;
    if (disc <= 0.0) return null;
    const root = Math.sqrt(disc);
    let t = -b - root;
    if (t < 1e-4) {
      t = -b + root;
      if (t < 1e-4) return null;
    }
    const pt = ray.origin.plus(ray.dir.mul(t));
    const n = pt.minus(this.center).mul(this.invRadius);
    return new Intersection(t, pt, n, this.surface);
  }
}

class Plane extends Geometry {
  constructor(normal, offset, surface) {
    super(surface);
    this.normal = normal.unit();
    this.offset = offset;
  }

  hit(ray) {
    const denom = this.normal.dot(ray.dir);
    if (denom > -1e-6 && denom < 1e-6) return null;
    const t = -(this.normal.dot(ray.origin) + this.offset) / denom;
    if (t < 1e-4) return null;
    const pt = ray.origin.plus(ray.dir.mul(t));
    return new Intersection(t, pt, this.normal, this.surface);
  }
}

class PointLight {
  constructor(pos, rgb) {
    this.pos = pos;
    this.rgb = rgb;
  }
}

class World {
  constructor(objects, lights, sky) {
    this.objects = objects;
    this.lights = lights;
    this.sky = sky;
  }

  nearest(ray) {
    let best = null;
    let bestT = 1e9;
    const objs = this.objects;
    for (let i = 0; i < objs.length; i++) {
      const h = objs[i].hit(ray);
      if (h !== null && h.dist < bestT) {
        best = h;
        bestT = h.dist;
      }
    }
    return best;
  }

  occluded(pt, dir, limit) {
    const sray = new Ray(pt.plus(dir.mul(1e-3)), dir);
    const objs = this.objects;
    for (let i = 0; i < objs.length; i++) {
      const h = objs[i].hit(sray);
      if (h !== null && h.dist < limit) return true;
    }
    return false;
  }

  shade(ray, depth) {
    const hit = this.nearest(ray);
    if (hit === null) return this.sky;

    const surf = hit.surface;
    const base = surf.sample(hit.point);
    let out = base.mul(surf.ambient);
    const view = ray.dir.mul(-1.0);

    const lights = this.lights;
    for (let i = 0; i < lights.length; i++) {
      const lt = lights[i];
      const delta = lt.pos.minus(hit.point);
      const dist = delta.mag();
      const ldir = delta.mul(1.0 / dist);
      if (this.occluded(hit.point, ldir, dist)) continue;

      const ndl = hit.normal.dot(ldir);
      if (ndl > 0.0) {
        out = out.plus(base.tint(lt.rgb).mul(surf.diffuse * ndl));
        const half = ldir.plus(view).unit();
        const ndh = hit.normal.dot(half);
        if (ndh > 0.0) {
          let p = ndh * ndh;
          p = p * p;
          p = p * p;
          p = p * p;
          out = out.plus(lt.rgb.mul(surf.specular * p));
        }
      }
    }

    if (depth > 0 && surf.mirror > 0.0) {
      const rdir = ray.dir.bounce(hit.normal).unit();
      const rray = new Ray(hit.point.plus(hit.normal.mul(1e-3)), rdir);
      const rcol = this.shade(rray, depth - 1);
      out = out.mul(1.0 - surf.mirror).plus(rcol.mul(surf.mirror));
    }

    return out;
  }
}

const world = new World(
  [
    new Plane(new Vec3(0, 1, 0), 1.2, new Surface(new Rgb(0.86, 0.86, 0.89), 0.12, 0.75, 0.2, 0.25, true)),
    new Sphere(new Vec3(-1.4, 0.0, -5.0), 1.2, new Surface(new Rgb(0.9, 0.22, 0.25), 0.1, 0.75, 0.6, 0.35, false)),
    new Sphere(new Vec3(1.5, -0.1, -5.6), 1.1, new Surface(new Rgb(0.2, 0.72, 0.45), 0.1, 0.75, 0.55, 0.3, false)),
    new Sphere(new Vec3(0.1, 1.35, -6.5), 0.9, new Surface(new Rgb(0.25, 0.45, 0.95), 0.1, 0.7, 0.75, 0.45, false)),
    new Sphere(new Vec3(-0.1, -0.75, -3.7), 0.45, new Surface(new Rgb(0.95, 0.82, 0.25), 0.1, 0.8, 0.65, 0.25, false)),
  ],
  [
    new PointLight(new Vec3(-4.0, 6.0, -1.5), new Rgb(1.0, 0.98, 0.95)),
    new PointLight(new Vec3(5.0, 4.0, -2.0), new Rgb(0.55, 0.65, 0.85)),
  ],
  new Rgb(0.08, 0.12, 0.22)
);

const W = 96;
const H = 72;
const DEPTH = 3;
const cam = new Vec3(0.0, 0.4, 0.0);
const ratio = W / H;

let checksum = 0x811c9dc5;
for (let y = 0; y < H; y++) {
  const vy = 1.0 - (2.0 * (y + 0.5)) / H;
  for (let x = 0; x < W; x++) {
    const vx = ((2.0 * (x + 0.5)) / W - 1.0) * ratio;
    const dir = new Vec3(vx, vy, -1.6).unit();
    const col = world.shade(new Ray(cam, dir), DEPTH);
    checksum = Math.imul(checksum ^ col.pack(), 0x01000193) >>> 0;
  }
}

_print("RESULT " + checksum);
