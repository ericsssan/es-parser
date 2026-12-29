function f(o) {
  with (o) return o;
}
with (o) {
  (function () { return; });
  (() => { return; });
  ({ m() { return; } });
  class A { m() { return; } }
}
