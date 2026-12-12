/* SPDX-License-Identifier: Apache-2.0. HdcCtl bounded JSON wire parser. */
#ifndef HDCCTL_AGENT_JSON_H
#define HDCCTL_AGENT_JSON_H
#include <cmath>
#include <cstdlib>
#include <map>
#include <string>

namespace hdcagent {

inline std::string JsonQuote(const std::string& value)
{
    static const char* hex = "0123456789abcdef";
    std::string out = "\"";
    for (unsigned char ch : value) {
        switch (ch) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (ch < 32) { out += "\\u00"; out += hex[ch >> 4]; out += hex[ch & 15]; }
                else out += static_cast<char>(ch);
        }
    }
    return out + '"';
}

struct JsonField {
    char kind = 0;
    std::string raw;
    std::string text;
    double number = 0;
};

class JsonObject {
public:
    bool Parse(const std::string& input)
    {
        input_ = &input;
        pos_ = 0;
        fields_.clear();
        Space();
        if (!Object(0, true)) return false;
        Space();
        return pos_ == input.size();
    }
    std::string Text(const std::string& name) const
    {
        auto it = fields_.find(name);
        return it != fields_.end() && it->second.kind == 's' ? it->second.text : "";
    }
    std::string ObjectRaw(const std::string& name) const
    {
        auto it = fields_.find(name);
        return it != fields_.end() && it->second.kind == '{' ? it->second.raw : "";
    }
    double Number(const std::string& name, double fallback = 0) const
    {
        auto it = fields_.find(name);
        return it != fields_.end() && it->second.kind == 'n' ? it->second.number : fallback;
    }
private:
    char Peek() const { return pos_ < input_->size() ? (*input_)[pos_] : '\0'; }
    void Space() { while (Peek() == ' ' || Peek() == '\r' || Peek() == '\n' || Peek() == '\t') ++pos_; }
    bool Take(char value) { if (Peek() != value) return false; ++pos_; return true; }
    bool Hex4(unsigned& value)
    {
        value = 0;
        for (int i = 0; i < 4; ++i) {
            const char c = Peek();
            int digit = c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 :
                c >= 'A' && c <= 'F' ? c - 'A' + 10 : -1;
            if (digit < 0) return false;
            value = (value << 4) | static_cast<unsigned>(digit);
            ++pos_;
        }
        return true;
    }
    static void Utf8(std::string& out, unsigned code)
    {
        if (code <= 0x7f) out += static_cast<char>(code);
        else if (code <= 0x7ff) { out += static_cast<char>(0xc0 | code >> 6); out += static_cast<char>(0x80 | (code & 63)); }
        else if (code <= 0xffff) {
            out += static_cast<char>(0xe0 | code >> 12); out += static_cast<char>(0x80 | ((code >> 6) & 63));
            out += static_cast<char>(0x80 | (code & 63));
        } else {
            out += static_cast<char>(0xf0 | code >> 18); out += static_cast<char>(0x80 | ((code >> 12) & 63));
            out += static_cast<char>(0x80 | ((code >> 6) & 63)); out += static_cast<char>(0x80 | (code & 63));
        }
    }
    bool String(std::string& out)
    {
        if (!Take('"')) return false;
        while (pos_ < input_->size()) {
            unsigned char c = static_cast<unsigned char>((*input_)[pos_++]);
            if (c == '"') return true;
            if (c < 32) return false;
            if (c != '\\') { out += static_cast<char>(c); continue; }
            if (pos_ >= input_->size()) return false;
            const char escaped = (*input_)[pos_++];
            switch (escaped) {
                case '"': case '\\': case '/': out += escaped; break;
                case 'b': out += '\b'; break;
                case 'f': out += '\f'; break;
                case 'n': out += '\n'; break;
                case 'r': out += '\r'; break;
                case 't': out += '\t'; break;
                case 'u': {
                    unsigned code;
                    if (!Hex4(code)) return false;
                    if (code >= 0xd800 && code <= 0xdbff) {
                        unsigned low;
                        if (!Take('\\') || !Take('u') || !Hex4(low) || low < 0xdc00 || low > 0xdfff) return false;
                        code = 0x10000 + ((code - 0xd800) << 10) + low - 0xdc00;
                    } else if (code >= 0xdc00 && code <= 0xdfff) return false;
                    Utf8(out, code);
                    break;
                }
                default: return false;
            }
        }
        return false;
    }
    bool Object(int depth, bool capture)
    {
        if (depth > 32 || !Take('{')) return false;
        Space();
        if (Take('}')) return true;
        for (;;) {
            std::string key;
            if (!String(key)) return false;
            Space();
            if (!Take(':')) return false;
            Space();
            JsonField field;
            if (!Value(depth + 1, field)) return false;
            if (capture && !fields_.emplace(key, std::move(field)).second) return false;
            Space();
            if (Take('}')) return true;
            if (!Take(',')) return false;
            Space();
        }
    }
    bool Value(int depth, JsonField& field)
    {
        if (depth > 32) return false;
        const auto start = pos_;
        const char c = Peek();
        field.kind = c;
        if (c == '"') { field.kind = 's'; if (!String(field.text)) return false; }
        else if (c == '{') { if (!Object(depth, false)) return false; }
        else if (c == '[') {
            ++pos_;
            Space();
            if (!Take(']')) {
                for (;;) {
                    JsonField ignored;
                    if (!Value(depth + 1, ignored)) return false;
                    Space();
                    if (Take(']')) break;
                    if (!Take(',')) return false;
                    Space();
                }
            }
        } else if (c == 't' || c == 'f' || c == 'n') {
            const std::string literal = c == 't' ? "true" : c == 'f' ? "false" : "null";
            if (input_->compare(pos_, literal.size(), literal) != 0) return false;
            pos_ += literal.size();
            field.kind = 'l';
        } else {
            field.kind = 'n';
            Take('-');
            if (!Take('0')) {
                if (Peek() < '1' || Peek() > '9') return false;
                while (Peek() >= '0' && Peek() <= '9') ++pos_;
            }
            if (Take('.')) {
                if (Peek() < '0' || Peek() > '9') return false;
                while (Peek() >= '0' && Peek() <= '9') ++pos_;
            }
            if (Peek() == 'e' || Peek() == 'E') {
                ++pos_;
                if (Peek() == '+' || Peek() == '-') ++pos_;
                if (Peek() < '0' || Peek() > '9') return false;
                while (Peek() >= '0' && Peek() <= '9') ++pos_;
            }
            field.number = std::strtod(input_->substr(start, pos_ - start).c_str(), nullptr);
            if (!std::isfinite(field.number)) return false;
        }
        field.raw = input_->substr(start, pos_ - start);
        return true;
    }
    const std::string* input_ = nullptr;
    size_t pos_ = 0;
    std::map<std::string, JsonField> fields_;
};
} // namespace hdcagent
#endif
