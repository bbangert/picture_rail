// What faces.c and crops.c have in common: the layers of a small neural
// network, without any library. Each program includes it once.
//
// Both run one picture and exit, so what they still hold then isn't freed.
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// channels, then rows, then columns
typedef struct {
  int c, h, w;
  float *d;
} Map;

static const float *weights, *weights_end;

static void die(const char *why) {
  fprintf(stderr, "%s\n", why);
  exit(1);
}

// The next `n` weights: they're stored in the order the layers run.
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
      int c = 0;
      for (; c + 4 <= in.c; c += 4) {
        const float *restrict a = row(in, c, y), *restrict b = row(in, c + 1, y);
        const float *restrict e = row(in, c + 2, y), *restrict f = row(in, c + 3, y);
        float wa = w[c], wb = w[c + 1], we = w[c + 2], wf = w[c + 3];
        for (int x = 0; x < in.w; x++) to[x] += a[x] * wa + b[x] * wb + e[x] * we + f[x] * wf;
      }
      for (; c < in.c; c++) {
        const float *restrict a = row(in, c, y);
        for (int x = 0; x < in.w; x++) to[x] += a[x] * w[c];
      }
    }
  return out;
}

// 3x3 within each channel, for every pixel (`step` 1) or every other (2).
static Map depthwise(Map in, int step) {
  const float *k = take(in.c * 9), *bias = take(in.c);
  Map out = map(in.c, in.h / step, in.w / step);
  // a row with a zero on either side
  float *restrict from = calloc(in.w + 2, sizeof(float));
  if (!from) die("out of memory");
  for (int c = 0; c < in.c; c++, k += 9)
    for (int y = 0; y < out.h; y++) {
      float *restrict to = row(out, c, y);
      for (int x = 0; x < out.w; x++) to[x] = bias[c];
      for (int ky = 0; ky < 3; ky++) {
        int sy = y * step + ky - 1;
        if (sy < 0 || sy >= in.h) continue;
        memcpy(from + 1, row(in, c, sy), in.w * sizeof(float));
        float l = k[ky * 3], m = k[ky * 3 + 1], r = k[ky * 3 + 2];
        if (step == 1)
          for (int x = 0; x < out.w; x++) to[x] += from[x] * l + from[x + 1] * m + from[x + 2] * r;
        else
          for (int x = 0; x < out.w; x++)
            to[x] += from[2 * x] * l + from[2 * x + 1] * m + from[2 * x + 2] * r;
      }
    }
  free(from);
  return out;
}

static unsigned char *read_file(const char *path, size_t bytes, const char *why) {
  unsigned char *data = malloc(bytes);
  FILE *file = fopen(path, "rb");
  if (!data || !file || fread(data, 1, bytes, file) != bytes || fgetc(file) != EOF) die(why);
  fclose(file);
  return data;
}

enum { MAX_SIDE = 1024 };

// A picture of `w` x `h` pixels of four bytes: red, green, blue and one
// that's ignored. The file is deleted once it's read: whoever wrote it may
// have been stopped since.
static unsigned char *read_picture(const char *path, int w, int h) {
  if (w < 1 || h < 1 || w > MAX_SIDE || h > MAX_SIDE) die("bad image size");
  unsigned char *rgba = read_file(path, (size_t)w * h * 4, "can't read the image");
  unlink(path);
  return rgba;
}
