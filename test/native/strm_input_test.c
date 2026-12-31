// Standalone bridge regression: cc -std=c11 -pthread test/native/strm_input_test.c -o /tmp/strm_test
#include <assert.h>
#include "../../native/strm_input.c"

static void expect_rejection(Context *c, int64_t id, int reason, int count) {
  int64_t event[4];
  assert(strm_poll(c, event) == 2);
  assert(event[0] == id && event[1] == reason);
  assert(event[2] == -13 && event[3] == count);
  assert(strm_poll(c, event) == 0);
}

int main(void) {
  Context *c = calloc(1, sizeof(*c));
  assert(c);
  init(&c->mutex, &c->changed);
  StreamInfo first, next, unused;
  assert(strm_add(c, 1, 128) == 1);
  assert(open_cb(c, "embyinput://1", &first) == 0);
  assert(open_cb(c, "embyinput://1", &unused) == -13);
  expect_rejection(c, 1, ALREADY_OPEN, 1);

  // A replay after EOF must report the old input as closed, even if the
  // next item is already registered by the time Dart polls the bridge.
  first.close_fn(first.cookie);
  assert(open_cb(c, "embyinput://1", &unused) == -13);
  assert(open_cb(c, "embyinput://1", &unused) == -13);
  assert(strm_add(c, 2, 128) == 1);
  assert(open_cb(c, "embyinput://2", &next) == 0);

  // Stage one read as read_cb would before sleeping, without a worker thread.
  Input *input = next.cookie;
  input->pending = 1;
  input->sequence = 7;
  input->requested = 1;
  int64_t event[4];
  assert(strm_poll(c, event) == 1);
  assert(event[0] == 2 && event[1] == 7 && event[2] == 0 && event[3] == 1);
  strm_complete(c, 2, 7, "x", 1);
  expect_rejection(c, 1, CLOSED_INPUT, 2);

  next.cancel_fn(next.cookie);
  assert(open_cb(c, "embyinput://2", &unused) == -13);
  expect_rejection(c, 2, CANCELLED_INPUT, 1);
  strm_release(c, 2);
  assert(open_cb(c, "embyinput://2", &unused) == -13);
  expect_rejection(c, 2, RETIRED_INPUT, 1);
  next.close_fn(next.cookie);
  assert(strm_poll(c, event) == 0);
  assert(open_cb(c, "embyinput://2", &unused) == -13);
  expect_rejection(c, 0, MISSING_INPUT, 1);
  assert(open_cb(c, "embyinput://1?private", &unused) == -13);
  expect_rejection(c, 0, BAD_URI, 1);
  strm_destroy(c);
  return 0;
}
