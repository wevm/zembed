// Exercises the C++ runtime: an exception caught frames away from its throw, the standard
// exception classes, std::string and std::unordered_set.
#include <cstdio>
#include <stdexcept>
#include <string>
#include <unordered_set>
#include <vector>

namespace {

struct Guard {
    int *count;
    ~Guard() { ++*count; }
};

[[gnu::noinline]] int thrower(int depth, int *unwound) {
    Guard guard{unwound};
    if (depth == 0) throw std::runtime_error("deep failure");
    return thrower(depth - 1, unwound) + 1;
}

void exceptions() {
    int unwound = 0;
    try {
        thrower(4, &unwound);
        std::printf("c++ throw: none\n");
    } catch (const std::exception &error) {
        std::printf("c++ throw: %s, %d frames unwound\n", error.what(), unwound);
    }
    try {
        std::vector<int> values(3);
        values.at(5) = 1;
    } catch (const std::out_of_range &) {
        std::printf("c++ out_of_range: caught\n");
    }
    try {
        throw 42;
    } catch (int value) {
        std::printf("c++ int: %d\n", value);
    }
}

void containers() {
    std::string text = "zembed";
    for (int i = 0; i < 5; i++) text += std::to_string(i * i);
    text.append(" runtime");
    std::printf("c++ string: %s %zu %zu\n", text.c_str(), text.size(), text.find("16"));
    std::unordered_set<std::string> words;
    for (int i = 0; i < 200; i++) words.insert("word" + std::to_string(i % 70));
    std::printf("c++ unordered_set: %zu %d %d\n", words.size(), (int)words.count("word69"),
                (int)words.count("word70"));
}

}  // namespace

extern "C" void cxx_tests(void) {
    exceptions();
    containers();
}
