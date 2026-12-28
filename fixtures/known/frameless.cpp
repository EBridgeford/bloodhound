// C++ without frame pointers: virtual calls, templates and a destructor between the work and main.
#include <memory>
#include <vector>
#include "known.h"

struct Shape {
    virtual ~Shape() = default;
    virtual uint64_t area(uint64_t x) const = 0;
};
template <int Units> struct Square : Shape {
    __attribute__((noinline)) uint64_t area(uint64_t x) const override { return spin(Units, x); }
};
NOINLINE uint64_t over_all(const std::vector<std::unique_ptr<Shape>> &v, uint64_t x) {
    for (const auto &s : v) x = s->area(x) + 1;
    return x;
}

int main() {
    truth_start = mono();
    std::vector<std::unique_ptr<Shape>> v;
    v.push_back(std::make_unique<Square<14>>());
    v.push_back(std::make_unique<Square<6>>());
    uint64_t ns = 0;
    for (int r = 0; r < 80; r++) TIMED(ns, over_all(v, (uint64_t)r));
    truth_begin("cpp");
    truth_add(",\"under\":{\"over_all\":%lu}", ns);
    truth_end();
    puts("cpp done");
    return 0;
}
