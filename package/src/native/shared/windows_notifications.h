#pragma once

#include <map>
#include <string>
#include <utility>

namespace electrobun {
// The dispatcher thread owns the active balloon IDs, including basic
// notifications with no click metadata. Version 4 uses only 16 bits per ID.
class BalloonRegistry {
    std::map<unsigned, std::string> active;
    unsigned last = 1;
public:
    unsigned add(const std::string& payload) {
        for (unsigned attempt = 0; attempt < 0xfffeu; ++attempt) {
            last = last % 0xfffeu + 1;
            if (active.emplace(last, payload).second) return last;
        }
        return 0;
    }

    bool finish(unsigned id, std::string& payload) {
        auto it = active.find(id);
        if (it == active.end()) return false;
        payload = std::move(it->second);
        active.erase(it);
        return true;
    }
};
}
