// Says how good ways to crop a photo look, with GAIC (a network by Hui Zeng
// and others that learned it from people's scores, see priv/gaic/LICENSE).
//
//   crops WEIGHTS IMAGE WIDTH HEIGHT LEFT TOP RIGHT BOTTOM ...
//
// IMAGE holds WIDTH * HEIGHT pixels of four bytes: red, green, blue and one
// that's ignored, best with a short side of 256. Each crop is four fractions
// of the width and height. WEIGHTS holds the network's numbers as
// little-endian 16-bit floats, layer by layer.
//
// Prints a score for each crop. They only compare crops of the same photo.
#include "net.h"

enum { WEIGHTS = 1870515, REDUCED = 8, GRID = 9, HIDDEN = 768, LAST = 128 };

static float from_half(unsigned v) {
  int sign = v >> 15, power = v >> 10 & 31, rest = v & 1023;
  float size = power ? ldexpf(1024 + rest, power - 25) : ldexpf(rest, -24);
  return sign ? -size : size;
}

static void read_weights(const char *path) {
  unsigned char *half = read_file(path, WEIGHTS * 2, "can't read the weights");
  float *all = malloc(WEIGHTS * sizeof(float));
  if (!all) die("out of memory");
  for (int i = 0; i < WEIGHTS; i++) all[i] = from_half(half[2 * i] | half[2 * i + 1] << 8);
  free(half);
  weights = all;
  weights_end = all + WEIGHTS;
}

// Fills the channels of `out` from `first` on with `in`, stretched to its
// size (the corners stay corners) and times `k`.
static void stretch(Map out, int first, Map in, float k) {
  float step_y = (float)(in.h - 1) / (out.h - 1), step_x = (float)(in.w - 1) / (out.w - 1);
  for (int c = 0; c < in.c; c++)
    for (int y = 0; y < out.h; y++) {
      int y0 = fminf(y * step_y, in.h - 2);
      float v = y * step_y - y0;
      const float *a = row(in, c, y0), *b = row(in, c, y0 + 1);
      float *to = row(out, first + c, y);
      for (int x = 0; x < out.w; x++) {
        int x0 = fminf(x * step_x, in.w - 2);
        float u = x * step_x - x0;
        to[x] = k * ((a[x0] * (1 - u) + a[x0 + 1] * u) * (1 - v) +
                     (b[x0] * (1 - u) + b[x0 + 1] * u) * v);
      }
    }
}

// Halves the size: the largest of 3x3 pixels around every other one.
static Map pool(Map in) {
  Map out = map(in.c, in.h / 2, in.w / 2);
  for (int c = 0; c < in.c; c++)
    for (int y = 0; y < out.h; y++)
      for (int x = 0; x < out.w; x++) {
        float most = -1e30f;
        for (int sy = 2 * y - 1; sy <= 2 * y + 1; sy++)
          for (int sx = 2 * x - 1; sx <= 2 * x + 1; sx++)
            if (sy >= 0 && sx >= 0) most = fmaxf(most, row(in, c, sy)[sx]);
        row(out, c, y)[x] = most;
      }
  return out;
}

// ShuffleNetV2's building block. The first of a stage (`step` 2) halves the
// size, and works on all channels twice; the others leave half of them as
// they are. Then the channels of both halves take turns.
static Map block(Map in, int out_c, int step) {
  int half = out_c / 2;
  Map a = {half, in.h, in.w, in.d}, b = {half, in.h, in.w, row(in, half, 0)}, mid;
  if (step == 2) {
    mid = depthwise(in, 2);
    a = pointwise(mid, half);
    free(mid.d);
    relu(a);
    b = in;
  }
  mid = pointwise(b, half);
  relu(mid);
  b = depthwise(mid, step);
  free(mid.d);
  mid = pointwise(b, half);
  free(b.d);
  relu(mid);

  Map out = map(out_c, mid.h, mid.w);
  size_t plane = (size_t)mid.h * mid.w * sizeof(float);
  for (int c = 0; c < half; c++) {
    memcpy(row(out, 2 * c, 0), row(a, c, 0), plane);
    memcpy(row(out, 2 * c + 1, 0), row(mid, c, 0), plane);
  }
  free(mid.d);
  if (step == 2) free(a.d);
  return out;
}

static Map stage(Map in, int out_c, int blocks) {
  Map x = block(in, out_c, 2);
  for (int i = 1; i < blocks; i++) {
    Map next = block(x, out_c, 1);
    free(x.d);
    x = next;
  }
  return x;
}

static float between(Map m, int c, float y, float x) {
  int y0 = fminf(floorf(y), m.h - 2), x0 = fminf(floorf(x), m.w - 2);
  float v = y - y0, u = x - x0;
  const float *a = row(m, c, y0), *b = row(m, c, y0 + 1);
  return (a[x0] * (1 - u) + a[x0 + 1] * u) * (1 - v) + (b[x0] * (1 - u) + b[x0 + 1] * u) * v;
}

// One fully connected layer.
static void connect(const float *in, int in_n, float *out, int out_n, const float *k,
                    const float *bias) {
  for (int i = 0; i < out_n; i++, k += in_n) {
    float sum = bias[i];
    for (int j = 0; j < in_n; j++) sum += k[j] * in[j];
    out[i] = sum;
  }
}

static void relu_all(float *v, int n) {
  for (int i = 0; i < n; i++) v[i] = v[i] > 0 ? v[i] : 0;
}

// What's in the crop (the first channels) and what's left out (the rest),
// each on a grid of its own, in `out`.
static void sample(Map m, float left, float top, float right, float bottom, float *out) {
  static float at[2 * REDUCED][GRID + 1][GRID + 1];
  for (int c = 0; c < REDUCED; c++)
    for (int i = 0; i <= GRID; i++)
      for (int j = 0; j <= GRID; j++) {
        float y = top + i * (bottom - top + 1) / GRID, x = left + j * (right - left + 1) / GRID;
        at[c][i][j] = y >= m.h || x >= m.w ? 0 : between(m, c, y, x);
        y = i * (m.h - 1.001f) / GRID;
        x = j * (m.w - 1.001f) / GRID;
        int inside = y >= top && y <= bottom && x >= left && x <= right;
        at[REDUCED + c][i][j] = inside ? 0 : between(m, c, y, x);
      }
  for (int c = 0; c < 2 * REDUCED; c++)
    for (int i = 0; i < GRID; i++)
      for (int j = 0; j < GRID; j++)
        *out++ = (at[c][i][j] + at[c][i + 1][j] + at[c][i][j + 1] + at[c][i + 1][j + 1]) / 4;
}

static int multiple_of_32(int size) { return (size + 16) / 32 * 32; }

int main(int argc, char **argv) {
  if (argc < 5 || (argc - 5) % 4) die("usage: crops WEIGHTS IMAGE WIDTH HEIGHT [CROP...]");
  int w = atoi(argv[3]), h = atoi(argv[4]);
  if (nice(10) == -1) { /* only a courtesy to the screen */ }
  unsigned char *rgba = read_picture(argv[2], w, h);
  if (multiple_of_32(w) < 64 || multiple_of_32(h) < 64) die("bad image size");
  read_weights(argv[1]);

  static const float mean[] = {0.485, 0.456, 0.406}, spread[] = {0.229, 0.224, 0.225};
  Map photo = map(3, h, w);
  for (int c = 0; c < 3; c++)
    for (int i = 0; i < w * h; i++)
      row(photo, c, 0)[i] = (rgba[i * 4 + c] / 256.0f - mean[c]) / spread[c];
  free(rgba);
  Map in = map(3, multiple_of_32(h), multiple_of_32(w));
  stretch(in, 0, photo, 1);

  // The layers are in the order of the weights file.
  Map x = conv_in(in, 24);
  relu(x);
  Map fine = stage(pool(x), 116, 4);
  Map middle = stage(fine, 232, 8);
  Map coarse = stage(middle, 464, 4);

  Map all = map(fine.c + middle.c + coarse.c, middle.h, middle.w);
  stretch(all, 0, fine, 1);
  stretch(all, fine.c, middle, 1);
  stretch(all, fine.c + middle.c, coarse, 0.5);
  Map reduced = pointwise(all, REDUCED);

  enum { SAMPLED = 2 * REDUCED * GRID * GRID };
  const float *k1 = take(HIDDEN * SAMPLED), *bias1 = take(HIDDEN);
  const float *k2 = take(LAST * HIDDEN), *bias2 = take(LAST);
  const float *k3 = take(LAST), *bias3 = take(1);

  for (int i = 5; i < argc; i += 4) {
    static float sampled[SAMPLED], hidden[HIDDEN], last[LAST];
    float score;
    sample(reduced, atof(argv[i]) * reduced.w, atof(argv[i + 1]) * reduced.h,
           atof(argv[i + 2]) * reduced.w, atof(argv[i + 3]) * reduced.h, sampled);
    connect(sampled, SAMPLED, hidden, HIDDEN, k1, bias1);
    relu_all(hidden, HIDDEN);
    connect(hidden, HIDDEN, last, LAST, k2, bias2);
    relu_all(last, LAST);
    connect(last, LAST, &score, 1, k3, bias3);
    printf("%.4f\n", score);
  }
  return 0;
}
