// Shared CEF HTML preload injection. Include CEF response-filter declarations first.
#ifndef ELECTROBUN_CEF_RESPONSE_FILTER_H
#define ELECTROBUN_CEF_RESPONSE_FILTER_H

#include <algorithm>
#include <cstring>
#include <initializer_list>
#include <string>
#include "preload_script.h"

namespace electrobun {

class ElectrobunResponseFilter : public CefResponseFilter {
public:
    ElectrobunResponseFilter(const PreloadScript& script, const PreloadScript& custom)
        : scripts_(scriptTags(script.code, custom.code)) {}
    explicit ElectrobunResponseFilter(const std::string& script, const std::string& custom = "")
        : scripts_(scriptTags(script, custom)) {}

    bool InitFilter() override {
        output_.clear(); token_.clear(); outputOffset_ = 0;
        state_ = State::Prefix; quote_ = 0; dashes_ = 0;
        injected_ = scripts_.empty(); firstByte_ = true; expectDrainProbe_ = false;
        return true;
    }

    FilterStatus Filter(void* data_in, size_t data_in_size, size_t& data_in_read,
                        void* data_out, size_t data_out_size, size_t& data_out_written) override {
        const bool drainProbe = !data_in_size && expectDrainProbe_;
        expectDrainProbe_ = false;
        data_in_read = 0;
        data_out_written = 0;
        if (outputOffset_ == output_.size()) {
            output_.clear(); outputOffset_ = 0;
            // Bound retained input independently of response/chunk size. CEF
            // presents the unconsumed remainder again after draining output.
            data_in_read = std::min(data_in_size, size_t(65536));
            const auto* input = static_cast<const char*>(data_in);
            for (size_t i = 0; i < data_in_read; ++i) {
                if (injected_) { output_.append(input + i, data_in_read - i); break; }
                consume(input[i]);
            }
        }
        if (!data_in_size && !drainProbe && !injected_) {
            // A streamed, unfinished comment/tag cannot safely contain a
            // script. Fail malformed HTML instead of reporting a missing preload
            // as success after having already emitted the opening bytes.
            if (state_ != State::Prefix) return RESPONSE_FILTER_ERROR;
            inject();
        }
        const size_t count = std::min(output_.size() - outputOffset_, data_out_size);
        if (count) std::memcpy(data_out, output_.data() + outputOffset_, count);
        outputOffset_ += count;
        data_out_written = count;
        const auto status = injected_ && outputOffset_ == output_.size()
            ? RESPONSE_FILTER_DONE : RESPONSE_FILTER_NEED_MORE_DATA;
        // CEF immediately probes with empty input after a full output buffer
        // when all input was consumed. That is distinct from its final EOF
        // Drain(true) callback. Never finalize the prefix on such a probe.
        // See libcef/browser/net_service/response_filter_wrapper.cc.
        expectDrainProbe_ = status == RESPONSE_FILTER_NEED_MORE_DATA &&
            data_in_read == data_in_size && count == data_out_size && count != 0;
        return status;
    }

private:
    enum class State { Prefix, Opening, Bom, OtherEncoding, Comment, Declaration, Html, Head };
    std::string scripts_, output_, token_;
    size_t outputOffset_ = 0;
    State state_ = State::Prefix;
    char quote_ = 0;
    unsigned dashes_ = 0;
    bool injected_ = false, firstByte_ = true, expectDrainProbe_ = false;

    static std::string scriptTags(const std::string& script, const std::string& custom) {
        std::string result;
        for (const auto* source : {&script, &custom}) {
            if (!source->empty()) result += "<script>\n" + *source + "\n</script>\n";
        }
        return result;
    }
    static bool space(char c) {
        return c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\f';
    }
    static char lower(char c) { return c >= 'A' && c <= 'Z' ? c + ('a' - 'A') : c; }
    bool prefixOf(const char* value) const {
        for (size_t i = 0; i < token_.size(); ++i) {
            if (!value[i] || lower(token_[i]) != value[i]) return false;
        }
        return true;
    }
    bool openingTag(const char* name) const {
        const size_t length = std::strlen(name);
        if (token_.size() != length + 1) return false;
        for (size_t i = 0; i < length; ++i) if (lower(token_[i]) != name[i]) return false;
        const char last = token_.back();
        return space(last) || last == '/' || last == '>';
    }
    void inject() { output_ += scripts_; injected_ = true; }
    void finishTag(char c) {
        if (quote_) { if (c == quote_) quote_ = 0; }
        else if (c == '\'' || c == '"') quote_ = c;
        else if (c == '>') {
            if (state_ == State::Head) inject();
            state_ = State::Prefix;
        }
    }
    void consume(char c) {
        if (firstByte_) {
            firstByte_ = false;
            if (static_cast<unsigned char>(c) == 0xef) { state_ = State::Bom; token_ += c; return; }
            if (static_cast<unsigned char>(c) == 0xff || static_cast<unsigned char>(c) == 0xfe || c == 0) {
                state_ = State::OtherEncoding; token_ += c; return;
            }
        }
        switch (state_) {
            case State::Bom:
                token_ += c;
                if (token_.size() == 3) {
                    if (token_ != "\xef\xbb\xbf") inject();
                    output_ += token_; token_.clear(); state_ = State::Prefix;
                }
                return;
            case State::OtherEncoding:
                token_ += c;
                if (token_.size() == (token_[0] == 0 ? 4 : 2)) {
                    const bool unicodeBom = token_ == "\xff\xfe" || token_ == "\xfe\xff" ||
                        token_ == std::string("\0\0\xfe\xff", 4);
                    // UTF-16/32 HTML needs transcoding before UTF-8 injection.
                    // Preserve these documents unchanged, including split BOMs.
                    if (unicodeBom) injected_ = true; else inject();
                    output_ += token_; token_.clear(); state_ = State::Prefix;
                }
                return;
            case State::Prefix:
                if (space(c)) output_ += c;
                else if (c == '<') { token_ = c; state_ = State::Opening; }
                else { inject(); output_ += c; }
                return;
            case State::Opening:
                token_ += c;
                if (token_ == "<!--") {
                    output_ += token_; token_.clear(); state_ = State::Comment; dashes_ = 0;
                } else if (openingTag("<html") || openingTag("<head")) {
                    state_ = openingTag("<head") ? State::Head : State::Html;
                    output_ += token_; token_.clear(); finishTag(c);
                } else if (prefixOf("<!--") || prefixOf("<html") || prefixOf("<head")) {
                    // At most six ambiguous bytes are retained, even if the
                    // following comment, doctype or attributes span megabytes.
                } else if (token_.size() >= 2 && (token_[1] == '!' || token_[1] == '?')) {
                    state_ = State::Declaration;
                    output_ += token_;
                    for (char part : token_) finishTag(part);
                    token_.clear();
                } else {
                    // An omitted head is legal HTML. Insert before the first
                    // content/body tag so the parser creates an implicit head.
                    inject(); output_ += token_; token_.clear();
                }
                return;
            case State::Comment:
                output_ += c;
                if (c == '>' && dashes_ >= 2) { state_ = State::Prefix; dashes_ = 0; }
                else dashes_ = c == '-' ? std::min(dashes_ + 1, 2u) : 0;
                return;
            case State::Declaration:
            case State::Html:
            case State::Head:
                output_ += c; finishTag(c); return;
        }
    }
    IMPLEMENT_REFCOUNTING(ElectrobunResponseFilter);
};

} // namespace electrobun
#endif
