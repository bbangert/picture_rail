// Finds faces in a small image with YuNet (a 50,000-weight network by
// Shiqi Yu and others, see priv/yunet/LICENSE), without any library.
//
//   faces WEIGHTS IMAGE WIDTH HEIGHT [MIN_SCORE]
//
// IMAGE holds WIDTH * HEIGHT pixels of four bytes: red, green, blue and one
// that's ignored. WEIGHTS holds the network's numbers as little-endian floats,
// layer by layer, without the part that finds eyes, noses and mouths.
//
// Prints a line for each face, best first: score, left, top, width and height
// (the last four in pixels).
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum { WEIGHTS = 50854, MAX_SIDE = 1024, MAX_FACES = 64, MAX_FOUND = 4096 };

typedef struct {
  int c, h, w;
  float *d;
} Map;

typedef struct {
  float score, x, y, w, h;
} Face;

static const float *weights, *weights_end;

static void die(const char *why) {
  fprintf(stderr, "faces: %s\n", why);
  exit(1);
}

static const float *take(int n) {
  const float *at = weights;
  if (weights_end - weights < n) die("the weights file is too short");
  weights += n;
  return at;
}

static Map map(int c, int h, int w) {
  Map m = {c, h, w, calloc((size_t)c * h * w, sizeof(float))};
  if (!m.d) die("out of memory");
  return m;
}

static float *row(Map m, int c, int y) { return m.d + ((size_t)c * m.h + y) * m.w; }

static void relu(Map m) {
  size_t n = (size_t)m.c * m.h * m.w;
  for (size_t i = 0; i < n; i++) m.d[i] = m.d[i] > 0 ? m.d[i] : 0;
}

// The first layer: 3x3 over all channels, every other pixel.
static Map conv_in(Map in, int out_c) {
  const float *k = take(out_c * in.c * 9), *bias = take(out_c);
  Map out = map(out_c, in.h / 2, in.w / 2);
  for (int o = 0; o < out_c; o++)
    for (int y = 0; y < out.h; y++) {
      float *to = row(out, o, y);
      for (int x = 0; x < out.w; x++) to[x] = bias[o];
      for (int c = 0; c < in.c; c++)
        for (int ky = 0; ky < 3; ky++) {
          int sy = 2 * y + ky - 1;
          if (sy < 0 || sy >= in.h) continue;
          const float *from = row(in, c, sy), *w = k + (o * in.c + c) * 9 + ky * 3;
          to[0] += from[0] * w[1] + from[1] * w[2];
          for (int x = 1; x < out.w; x++)
            to[x] += from[2 * x - 1] * w[0] + from[2 * x] * w[1] + from[2 * x + 1] * w[2];
        }
    }
  return out;
}

// 1x1 over all channels, a row at a time and four channels at once.
static Map pointwise(Map in, int out_c) {
  const float *k = take(out_c * in.c), *bias = take(out_c);
  Map out = map(out_c, in.h, in.w);
  for (int y = 0; y < in.h; y++)
    for (int o = 0; o < out_c; o++) {
      float *restrict to = row(out, o, y);
      const float *w = k + o * in.c;
      for (int x = 0; x < in.w; x++) to[x] = bias[o];
      for (int c = 0; c < in.c; c += 4) {
        const float *restrict a = row(in, c, y), *restrict b = row(in, c + 1, y);
        const float *restrict e = row(in, c + 2, y), *restrict f = row(in, c + 3, y);
        float wa = w[c], wb = w[c + 1], we = w[c + 2], wf = w[c + 3];
        for (int x = 0; x < in.w; x++) to[x] += a[x] * wa + b[x] * wb + e[x] * we + f[x] * wf;
      }
    }
  return out;
}

// 3x3 within each channel.
static Map depthwise(Map in) {
  const float *k = take(in.c * 9), *bias = take(in.c);
  Map out = map(in.c, in.h, in.w);
  int last = in.w - 1;
  for (int c = 0; c < in.c; c++, k += 9)
    for (int y = 0; y < in.h; y++) {
      float *restrict to = row(out, c, y);
      for (int x = 0; x < in.w; x++) to[x] = bias[c];
      for (int ky = 0; ky < 3; ky++) {
        int sy = y + ky - 1;
        if (sy < 0 || sy >= in.h) continue;
        const float *restrict from = row(in, c, sy);
        float l = k[ky * 3], m = k[ky * 3 + 1], r = k[ky * 3 + 2];
        to[0] += from[0] * m + from[1] * r;
        for (int x = 1; x < last; x++) to[x] += from[x - 1] * l + from[x] * m + from[x + 1] * r;
        to[last] += from[last - 1] * l + from[last] * m;
      }
    }
  return out;
}

// The network's building block; frees its input unless told to keep it.
static Map unit(Map in, int out_c, int keep, int activate) {
  Map mid = pointwise(in, out_c), out = depthwise(mid);
  free(mid.d);
  if (!keep) free(in.d);
  if (activate) relu(out);
  return out;
}

static Map pool(Map in, int keep) {
  Map out = map(in.c, in.h / 2, in.w / 2);
  for (int c = 0; c < in.c; c++)
    for (int y = 0; y < out.h; y++) {
      const float *a = row(in, c, 2 * y), *b = row(in, c, 2 * y + 1);
      float *to = row(out, c, y);
      for (int x = 0; x < out.w; x++)
        to[x] = fmaxf(fmaxf(a[2 * x], a[2 * x + 1]), fmaxf(b[2 * x], b[2 * x + 1]));
    }
  if (!keep) free(in.d);
  return out;
}

// Adds `small`, doubled in size, to `big`.
static void add_doubled(Map big, Map small) {
  for (int c = 0; c < big.c; c++)
    for (int y = 0; y < big.h; y++) {
      const float *from = row(small, c, y / 2);
      float *to = row(big, c, y);
      for (int x = 0; x < big.w; x++) to[x] += from[x / 2];
    }
}

static float sigmoid(float v) { return 1 / (1 + expf(-v)); }

static int by_score(const void *a, const void *b) {
  float d = ((const Face *)b)->score - ((const Face *)a)->score;
  return (d > 0) - (d < 0);
}

static float overlap(Face a, Face b) {
  float w = fminf(a.x + a.w, b.x + b.w) - fmaxf(a.x, b.x);
  float h = fminf(a.y + a.h, b.y + b.h) - fmaxf(a.y, b.y);
  if (w <= 0 || h <= 0) return 0;
  return w * h / (a.w * a.h + b.w * b.h - w * h);
}

int main(int argc, char **argv) {
  if (argc < 5) die("usage: faces WEIGHTS IMAGE WIDTH HEIGHT [MIN_SCORE]");
  int w = atoi(argv[3]), h = atoi(argv[4]);
  float min_score = argc > 5 ? atof(argv[5]) : 0.6f;
  if (w < 1 || h < 1 || w > MAX_SIDE || h > MAX_SIDE) die("bad image size");
  if (nice(10) == -1) { /* only a courtesy to the screen */ }

  static float all_weights[WEIGHTS];
  FILE *file = fopen(argv[1], "rb");
  if (!file || fread(all_weights, sizeof(float), WEIGHTS, file) != WEIGHTS)
    die("can't read the weights");
  fclose(file);
  weights = all_weights;
  weights_end = all_weights + WEIGHTS;

  size_t bytes = (size_t)w * h * 4;
  unsigned char *rgba = malloc(bytes);
  file = fopen(argv[2], "rb");
  if (!rgba || !file || fread(rgba, 1, bytes, file) != bytes) die("can't read the image");
  fclose(file);

  // The network takes blue, green, red, in sizes that are a multiple of 32.
  Map in = map(3, (h + 31) / 32 * 32, (w + 31) / 32 * 32);
  for (int c = 0; c < 3; c++)
    for (int y = 0; y < h; y++)
      for (int x = 0; x < w; x++) row(in, c, y)[x] = rgba[((size_t)y * w + x) * 4 + 2 - c];
  free(rgba);

  // The layers are in the order of the weights file.
  Map x = conv_in(in, 16);
  free(in.d);
  relu(x);
  x = unit(x, 16, 0, 1);
  x = pool(x, 0);
  x = unit(x, 16, 0, 1);
  x = unit(x, 32, 0, 1);
  x = unit(x, 32, 0, 1);
  x = unit(x, 64, 0, 1);
  x = pool(x, 0);
  x = unit(x, 64, 0, 1);
  Map p8 = unit(x, 64, 0, 1);
  x = unit(pool(p8, 1), 64, 0, 1);
  Map p16 = unit(x, 64, 0, 1);
  x = unit(pool(p16, 1), 64, 0, 1);
  x = unit(x, 64, 0, 1);
  Map f[3];
  f[2] = unit(x, 64, 0, 1);
  add_doubled(p16, f[2]);
  f[1] = unit(p16, 64, 0, 1);
  add_doubled(p8, f[1]);
  f[0] = unit(p8, 64, 0, 1);

  Map cls[3], box[3], obj[3];
  for (int i = 0; i < 3; i++) cls[i] = unit(f[i], 1, 1, 0);
  for (int i = 0; i < 3; i++) box[i] = unit(f[i], 4, 1, 0);
  for (int i = 0; i < 3; i++) obj[i] = unit(f[i], 1, 1, 0);

  static Face found[MAX_FOUND];
  int n = 0;
  for (int i = 0; i < 3; i++) {
    float step = 8 << i;
    for (int r = 0; r < cls[i].h; r++)
      for (int c = 0; c < cls[i].w; c++) {
        float score = sqrtf(sigmoid(row(cls[i], 0, r)[c]) * sigmoid(row(obj[i], 0, r)[c]));
        if (score < min_score || n == MAX_FOUND) continue;
        float bw = expf(row(box[i], 2, r)[c]) * step, bh = expf(row(box[i], 3, r)[c]) * step;
        float cx = (c + row(box[i], 0, r)[c]) * step, cy = (r + row(box[i], 1, r)[c]) * step;
        found[n++] = (Face){score, cx - bw / 2, cy - bh / 2, bw, bh};
      }
  }

  // Of overlapping ones, the best stays.
  qsort(found, n, sizeof(Face), by_score);
  Face kept[MAX_FACES];
  int k = 0;
  for (int i = 0; i < n && k < MAX_FACES; i++) {
    int j = 0;
    while (j < k && overlap(found[i], kept[j]) <= 0.3f) j++;
    if (j == k) kept[k++] = found[i];
  }
  for (int i = 0; i < k; i++)
    printf("%.3f %.1f %.1f %.1f %.1f\n", kept[i].score, kept[i].x, kept[i].y, kept[i].w, kept[i].h);
  return 0;
}
