// Finds faces in a small image with YuNet (a 50,000-weight network by
// Shiqi Yu and others, see priv/yunet/LICENSE).
//
//   faces WEIGHTS IMAGE WIDTH HEIGHT [MIN_SCORE]
//
// IMAGE holds WIDTH * HEIGHT pixels of four bytes: red, green, blue and one
// that's ignored. WEIGHTS holds the network's numbers as little-endian floats,
// layer by layer, without the part that finds eyes, noses and mouths.
//
// Prints a line for each face, best first: score, left, top, width and height
// (the last four in pixels).
#include "net.h"

enum { WEIGHTS = 50854, MAX_FACES = 64, MAX_FOUND = 4096 };

typedef struct {
  float score, x, y, w, h;
} Face;

// The network's building block; frees its input unless told to keep it.
static Map unit(Map in, int out_c, int keep, int activate) {
  Map mid = pointwise(in, out_c), out = depthwise(mid, 1);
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
  if (nice(10) == -1) { /* only a courtesy to the screen */ }

  weights = (float *)read_file(argv[1], WEIGHTS * sizeof(float), "can't read the weights");
  weights_end = weights + WEIGHTS;
  unsigned char *rgba = read_picture(argv[2], w, h);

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
