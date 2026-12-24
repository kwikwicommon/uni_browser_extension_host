#include <algorithm>
#include <atomic>
#include <cctype>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <fstream>
#include <map>
#include <mutex>
#include <optional>
#include <sstream>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <fcntl.h>
#include <io.h>
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <winreg.h>
#else
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>
#ifdef __APPLE__
#import <Foundation/Foundation.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <sys/event.h>
#include <sys/time.h>
#elif defined(__linux__)
#include <sys/inotify.h>
#endif
#endif

#ifndef LOCAL_APP_BRIDGE_APP_ID
#define LOCAL_APP_BRIDGE_APP_ID "localapp"
#endif

namespace {

constexpr uint32_t kMaxMessageBytes = 1024u * 1024u;
constexpr int kHttpTimeoutMs = 1500;
constexpr int kWatchDebounceMs = 30;
constexpr int kWatchMaxDebounceMs = 100;

std::mutex g_stdout_mutex;

// -----------------------------------------------------------------------------
// String / Time / Path Helpers
// -----------------------------------------------------------------------------

std::string trim(const std::string& input) {
    size_t start = 0;
    while (start < input.size() &&
           std::isspace(static_cast<unsigned char>(input[start]))) {
        ++start;
    }
    size_t end = input.size();
    while (end > start &&
           std::isspace(static_cast<unsigned char>(input[end - 1]))) {
        --end;
    }
    return input.substr(start, end - start);
}

std::string toLowerAscii(std::string value) {
    for (char& ch : value) {
        ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
    }
    return value;
}

bool startsWith(const std::string& value, const std::string& prefix) {
    return value.size() >= prefix.size() &&
           value.compare(0, prefix.size(), prefix) == 0;
}

std::string iso8601UtcNow() {
    using namespace std::chrono;
    const auto now = system_clock::now();
    const auto ms = duration_cast<milliseconds>(now.time_since_epoch()) % 1000;
    const std::time_t secs = system_clock::to_time_t(now);
    std::tm utc_tm{};
#ifdef _WIN32
    gmtime_s(&utc_tm, &secs);
#else
    gmtime_r(&secs, &utc_tm);
#endif
    char buf[64];
    std::snprintf(
        buf, sizeof(buf), "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
        utc_tm.tm_year + 1900, utc_tm.tm_mon + 1, utc_tm.tm_mday,
        utc_tm.tm_hour, utc_tm.tm_min, utc_tm.tm_sec,
        static_cast<int>(ms.count()));
    return std::string(buf);
}

std::string jsonEscape(const std::string& input) {
    std::string out;
    out.reserve(input.size() + 8);
    for (unsigned char ch : input) {
        switch (ch) {
            case '\"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b"; break;
            case '\f': out += "\\f"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (ch < 0x20) {
                    char esc[7];
                    std::snprintf(esc, sizeof(esc), "\\u%04x", ch);
                    out += esc;
                } else {
                    out.push_back(static_cast<char>(ch));
                }
                break;
        }
    }
    return out;
}

#ifdef _WIN32
std::wstring utf8ToWide(const std::string& input) {
    if (input.empty()) return std::wstring();
    const int needed = MultiByteToWideChar(
        CP_UTF8, 0, input.data(), static_cast<int>(input.size()), nullptr, 0);
    if (needed <= 0) return std::wstring();
    std::wstring out(static_cast<size_t>(needed), L'\0');
    MultiByteToWideChar(
        CP_UTF8, 0, input.data(), static_cast<int>(input.size()), out.data(), needed);
    return out;
}

std::string wideToUtf8(const std::wstring& input) {
    if (input.empty()) return std::string();
    const int needed = WideCharToMultiByte(
        CP_UTF8, 0, input.data(), static_cast<int>(input.size()),
        nullptr, 0, nullptr, nullptr);
    if (needed <= 0) return std::string();
    std::string out(static_cast<size_t>(needed), '\0');
    WideCharToMultiByte(
        CP_UTF8, 0, input.data(), static_cast<int>(input.size()),
        out.data(), needed, nullptr, nullptr);
    return out;
}

std::string getEnvUtf8(const char* name) {
    const std::wstring wname = utf8ToWide(name);
    const wchar_t* val = _wgetenv(wname.c_str());
    return val ? wideToUtf8(val) : std::string();
}
#else
std::string getEnvUtf8(const char* name) {
    const char* val = std::getenv(name);
    return val ? std::string(val) : std::string();
}
#endif

std::string resolveAppId() {
    const std::string env = trim(getEnvUtf8("LOCAL_APP_BRIDGE_APP_ID"));
    if (!env.empty()) return env;
    return std::string(LOCAL_APP_BRIDGE_APP_ID);
}

std::string defaultNativeHostName(const std::string& appId) {
    std::string slug;
    bool prevDot = true;
    for (unsigned char ch : appId) {
        const char lower = static_cast<char>(std::tolower(ch));
        if ((lower >= 'a' && lower <= 'z') || (lower >= '0' && lower <= '9')) {
            slug.push_back(lower);
            prevDot = false;
        } else if (!prevDot) {
            slug.push_back('.');
            prevDot = true;
        }
    }
    while (!slug.empty() && slug.front() == '.') slug.erase(slug.begin());
    while (!slug.empty() && slug.back() == '.') slug.pop_back();
    if (slug.empty()) slug = "localapp";
    return "com." + slug + ".bridge";
}

std::string resolveUnsandboxedHome() {
    std::string home = getEnvUtf8("HOME");
    if (home.empty()) home = getEnvUtf8("USERPROFILE");
    const std::string marker = "/Library/Containers/";
    const size_t pos = home.find(marker);
    if (pos != std::string::npos && pos > 0) {
        return home.substr(0, pos);
    }
    return home;
}

bool isIgnoredBrowserArg(const std::string& arg) {
    return startsWith(arg, "chrome-extension://") ||
           startsWith(arg, "moz-extension://") ||
           startsWith(arg, "safari-web-extension://") ||
           startsWith(arg, "--");
}

std::string resolveStateFilePath(int argc, char* argv[], const std::string& appId) {
    const std::string envState = trim(getEnvUtf8("LOCAL_APP_BRIDGE_STATE"));
    if (!envState.empty()) return envState;

    if (argc > 1 && argv[1] != nullptr && argv[1][0] != '\0') {
        const std::string firstArg(argv[1]);
        if (!isIgnoredBrowserArg(firstArg)) {
            return firstArg;
        }
    }

    const std::string home = resolveUnsandboxedHome();
    if (home.empty()) {
        return "extension-bridge/native-host-state.json";
    }
#ifdef __APPLE__
    return home + "/Library/Application Support/" + appId +
           "/extension-bridge/native-host-state.json";
#elif defined(_WIN32)
    std::string appData = getEnvUtf8("APPDATA");
    if (appData.empty()) {
        appData = home + "\\AppData\\Roaming";
    }
    return appData + "\\" + appId + "\\extension-bridge\\native-host-state.json";
#else
    return home + "/.local/share/" + appId +
           "/extension-bridge/native-host-state.json";
#endif
}

std::pair<std::string, std::string> splitParentAndName(const std::string& path) {
    const size_t pos = path.find_last_of("/\\");
    if (pos == std::string::npos) {
        return {".", path};
    }
    if (pos == 0) {
        return {path.substr(0, 1), path.substr(1)};
    }
    return {path.substr(0, pos), path.substr(pos + 1)};
}

bool ensureDirectoriesExist(const std::string& dirPath) {
    if (dirPath.empty() || dirPath == ".") return true;
#ifdef _WIN32
    std::string current;
    current.reserve(dirPath.size());
    for (size_t i = 0; i < dirPath.size(); ++i) {
        const char ch = dirPath[i];
        current.push_back(ch);
        if (ch == '\\' || ch == '/' || i + 1 == dirPath.size()) {
            if (current.size() == 2 && current[1] == ':') continue;
            if (current.size() == 3 && current[1] == ':' &&
                (current[2] == '\\' || current[2] == '/')) {
                continue;
            }
            const std::wstring wcur = utf8ToWide(current);
            if (!wcur.empty()) {
                CreateDirectoryW(wcur.c_str(), nullptr);
            }
        }
    }
    const DWORD attrs = GetFileAttributesW(utf8ToWide(dirPath).c_str());
    return attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0;
#else
    std::string current;
    current.reserve(dirPath.size());
    for (size_t i = 0; i < dirPath.size(); ++i) {
        const char ch = dirPath[i];
        current.push_back(ch);
        if ((ch == '/' && current.size() > 1) || i + 1 == dirPath.size()) {
            if (mkdir(current.c_str(), 0755) != 0 && errno != EEXIST) {
                struct stat st{};
                if (stat(current.c_str(), &st) != 0 || !S_ISDIR(st.st_mode)) {
                    return false;
                }
            }
        }
    }
    struct stat st{};
    return stat(dirPath.c_str(), &st) == 0 && S_ISDIR(st.st_mode);
#endif
}

std::optional<std::string> readTextFile(const std::string& path) {
#ifdef _WIN32
    const std::wstring wpath = utf8ToWide(path);
    FILE* fp = _wfopen(wpath.c_str(), L"rb");
    if (!fp) return std::nullopt;
    std::string content;
    char buf[4096];
    while (true) {
        const size_t n = std::fread(buf, 1, sizeof(buf), fp);
        if (n > 0) content.append(buf, n);
        if (n < sizeof(buf)) break;
    }
    std::fclose(fp);
    return content;
#else
    std::ifstream ifs(path, std::ios::binary);
    if (!ifs.is_open()) return std::nullopt;
    std::ostringstream oss;
    oss << ifs.rdbuf();
    return oss.str();
#endif
}

// -----------------------------------------------------------------------------
// Lightweight Strict Recursive-Descent JSON Parser
// -----------------------------------------------------------------------------

struct JsonValue {
    enum class Type { Null, Bool, Int, Double, String, Array, Object };
    Type type = Type::Null;
    bool boolVal = false;
    int64_t intVal = 0;
    double doubleVal = 0.0;
    std::string strVal;
    std::vector<JsonValue> arrVal;
    std::map<std::string, JsonValue> objVal;

    const JsonValue* get(const std::string& key) const {
        if (type != Type::Object) return nullptr;
        const auto it = objVal.find(key);
        return it == objVal.end() ? nullptr : &it->second;
    }

    std::optional<std::string> getString(const std::string& key) const {
        const JsonValue* v = get(key);
        if (v && v->type == Type::String) return v->strVal;
        return std::nullopt;
    }

    std::optional<std::string> getFirstNonEmptyString(
        const std::vector<const char*>& keys) const {
        for (const char* key : keys) {
            const auto v = getString(key);
            if (v.has_value()) {
                const std::string t = trim(*v);
                if (!t.empty()) return t;
            }
        }
        return std::nullopt;
    }

    std::optional<bool> getBool(const std::string& key) const {
        const JsonValue* v = get(key);
        if (v && v->type == Type::Bool) return v->boolVal;
        return std::nullopt;
    }

    std::optional<int64_t> getInt(const std::string& key) const {
        const JsonValue* v = get(key);
        if (!v) return std::nullopt;
        if (v->type == Type::Int) return v->intVal;
        if (v->type == Type::String) {
            const std::string s = trim(v->strVal);
            if (!s.empty() && std::all_of(s.begin(), s.end(), [](unsigned char c) {
                    return std::isdigit(c) != 0;
                })) {
                try {
                    return std::stoll(s);
                } catch (...) {
                    return std::nullopt;
                }
            }
        }
        return std::nullopt;
    }
};

class JsonParser {
public:
    explicit JsonParser(const std::string& src) : src_(src) {}

    std::optional<JsonValue> parseRoot() {
        skipWs();
        auto val = parseValue(0);
        if (!val.has_value()) return std::nullopt;
        skipWs();
        if (pos_ != src_.size()) return std::nullopt;
        return val;
    }

private:
    static constexpr int kMaxDepth = 64;
    const std::string& src_;
    size_t pos_ = 0;

    void skipWs() {
        while (pos_ < src_.size()) {
            const unsigned char c = static_cast<unsigned char>(src_[pos_]);
            if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
                ++pos_;
            } else {
                break;
            }
        }
    }

    std::optional<JsonValue> parseValue(int depth) {
        if (depth > kMaxDepth) return std::nullopt;
        skipWs();
        if (pos_ >= src_.size()) return std::nullopt;
        const char c = src_[pos_];
        if (c == '{') return parseObject(depth + 1);
        if (c == '[') return parseArray(depth + 1);
        if (c == '\"') {
            auto s = parseString();
            if (!s.has_value()) return std::nullopt;
            JsonValue v;
            v.type = JsonValue::Type::String;
            v.strVal = std::move(*s);
            return v;
        }
        if (c == 't') return parseLiteral("true", true);
        if (c == 'f') return parseLiteral("false", false);
        if (c == 'n') return parseNull();
        if (c == '-' || (c >= '0' && c <= '9')) return parseNumber();
        return std::nullopt;
    }

    std::optional<JsonValue> parseLiteral(const char* lit, bool b) {
        const size_t len = std::strlen(lit);
        if (src_.compare(pos_, len, lit) != 0) return std::nullopt;
        pos_ += len;
        JsonValue v;
        v.type = JsonValue::Type::Bool;
        v.boolVal = b;
        return v;
    }

    std::optional<JsonValue> parseNull() {
        if (src_.compare(pos_, 4, "null") != 0) return std::nullopt;
        pos_ += 4;
        return JsonValue{};
    }

    static void appendUtf8(std::string& out, uint32_t cp) {
        if (cp <= 0x7F) {
            out.push_back(static_cast<char>(cp));
        } else if (cp <= 0x7FF) {
            out.push_back(static_cast<char>(0xC0 | ((cp >> 6) & 0x1F)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else if (cp <= 0xFFFF) {
            out.push_back(static_cast<char>(0xE0 | ((cp >> 12) & 0x0F)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else if (cp <= 0x10FFFF) {
            out.push_back(static_cast<char>(0xF0 | ((cp >> 18) & 0x07)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        }
    }

    std::optional<uint32_t> parseHex4() {
        if (pos_ + 4 > src_.size()) return std::nullopt;
        uint32_t code = 0;
        for (int i = 0; i < 4; ++i) {
            const char c = src_[pos_++];
            code <<= 4;
            if (c >= '0' && c <= '9') code |= static_cast<uint32_t>(c - '0');
            else if (c >= 'a' && c <= 'f') code |= static_cast<uint32_t>(c - 'a' + 10);
            else if (c >= 'A' && c <= 'F') code |= static_cast<uint32_t>(c - 'A' + 10);
            else return std::nullopt;
        }
        return code;
    }

    std::optional<std::string> parseString() {
        if (pos_ >= src_.size() || src_[pos_] != '\"') return std::nullopt;
        ++pos_;
        std::string out;
        while (pos_ < src_.size()) {
            const unsigned char ch = static_cast<unsigned char>(src_[pos_++]);
            if (ch == '\"') return out;
            if (ch < 0x20) return std::nullopt;
            if (ch != '\\') {
                out.push_back(static_cast<char>(ch));
                continue;
            }
            if (pos_ >= src_.size()) return std::nullopt;
            const char esc = src_[pos_++];
            switch (esc) {
                case '\"': out.push_back('\"'); break;
                case '\\': out.push_back('\\'); break;
                case '/': out.push_back('/'); break;
                case 'b': out.push_back('\b'); break;
                case 'f': out.push_back('\f'); break;
                case 'n': out.push_back('\n'); break;
                case 'r': out.push_back('\r'); break;
                case 't': out.push_back('\t'); break;
                case 'u': {
                    auto cp = parseHex4();
                    if (!cp.has_value()) return std::nullopt;
                    if (*cp >= 0xD800 && *cp <= 0xDBFF && pos_ + 2 <= src_.size() &&
                        src_[pos_] == '\\' && src_[pos_ + 1] == 'u') {
                        pos_ += 2;
                        auto low = parseHex4();
                        if (!low.has_value() || *low < 0xDC00 || *low > 0xDFFF) {
                            return std::nullopt;
                        }
                        const uint32_t combined =
                            0x10000u + (((*cp - 0xD800u) << 10) | (*low - 0xDC00u));
                        appendUtf8(out, combined);
                    } else {
                        appendUtf8(out, *cp);
                    }
                    break;
                }
                default:
                    return std::nullopt;
            }
        }
        return std::nullopt;
    }

    std::optional<JsonValue> parseNumber() {
        const size_t start = pos_;
        if (src_[pos_] == '-') ++pos_;
        if (pos_ >= src_.size()) return std::nullopt;
        if (src_[pos_] == '0') {
            ++pos_;
        } else if (src_[pos_] >= '1' && src_[pos_] <= '9') {
            while (pos_ < src_.size() && src_[pos_] >= '0' && src_[pos_] <= '9') {
                ++pos_;
            }
        } else {
            return std::nullopt;
        }
        bool isFloat = false;
        if (pos_ < src_.size() && src_[pos_] == '.') {
            isFloat = true;
            ++pos_;
            if (pos_ >= src_.size() || src_[pos_] < '0' || src_[pos_] > '9') {
                return std::nullopt;
            }
            while (pos_ < src_.size() && src_[pos_] >= '0' && src_[pos_] <= '9') {
                ++pos_;
            }
        }
        if (pos_ < src_.size() && (src_[pos_] == 'e' || src_[pos_] == 'E')) {
            isFloat = true;
            ++pos_;
            if (pos_ < src_.size() && (src_[pos_] == '+' || src_[pos_] == '-')) {
                ++pos_;
            }
            if (pos_ >= src_.size() || src_[pos_] < '0' || src_[pos_] > '9') {
                return std::nullopt;
            }
            while (pos_ < src_.size() && src_[pos_] >= '0' && src_[pos_] <= '9') {
                ++pos_;
            }
        }
        const std::string token = src_.substr(start, pos_ - start);
        JsonValue v;
        try {
            if (isFloat) {
                v.type = JsonValue::Type::Double;
                v.doubleVal = std::stod(token);
            } else {
                v.type = JsonValue::Type::Int;
                v.intVal = std::stoll(token);
            }
        } catch (...) {
            return std::nullopt;
        }
        return v;
    }

    std::optional<JsonValue> parseArray(int depth) {
        ++pos_;  // '['
        JsonValue arr;
        arr.type = JsonValue::Type::Array;
        skipWs();
        if (pos_ < src_.size() && src_[pos_] == ']') {
            ++pos_;
            return arr;
        }
        while (pos_ < src_.size()) {
            auto item = parseValue(depth);
            if (!item.has_value()) return std::nullopt;
            arr.arrVal.push_back(std::move(*item));
            skipWs();
            if (pos_ < src_.size() && src_[pos_] == ',') {
                ++pos_;
                continue;
            }
            if (pos_ < src_.size() && src_[pos_] == ']') {
                ++pos_;
                return arr;
            }
            return std::nullopt;
        }
        return std::nullopt;
    }

    std::optional<JsonValue> parseObject(int depth) {
        ++pos_;  // '{'
        JsonValue obj;
        obj.type = JsonValue::Type::Object;
        skipWs();
        if (pos_ < src_.size() && src_[pos_] == '}') {
            ++pos_;
            return obj;
        }
        while (pos_ < src_.size()) {
            skipWs();
            auto key = parseString();
            if (!key.has_value()) return std::nullopt;
            skipWs();
            if (pos_ >= src_.size() || src_[pos_] != ':') return std::nullopt;
            ++pos_;
            auto val = parseValue(depth);
            if (!val.has_value()) return std::nullopt;
            obj.objVal[std::move(*key)] = std::move(*val);
            skipWs();
            if (pos_ < src_.size() && src_[pos_] == ',') {
                ++pos_;
                continue;
            }
            if (pos_ < src_.size() && src_[pos_] == '}') {
                ++pos_;
                return obj;
            }
            return std::nullopt;
        }
        return std::nullopt;
    }
};

std::optional<JsonValue> parseJson(const std::string& input) {
    JsonParser parser(input);
    return parser.parseRoot();
}

// -----------------------------------------------------------------------------
// Windows Uninstall Mode
// -----------------------------------------------------------------------------

#ifdef _WIN32
std::string normalizeWindowsPath(const std::string& input) {
    std::string out = trim(input);
    std::replace(out.begin(), out.end(), '/', '\\');
    while (out.size() > 3 && out.back() == '\\') {
        out.pop_back();
    }
    return toLowerAscii(out);
}

std::string getCurrentExecutablePathUtf8() {
    std::wstring buf(32768, L'\0');
    const DWORD len = GetModuleFileNameW(nullptr, buf.data(), static_cast<DWORD>(buf.size()));
    if (len == 0 || len >= buf.size()) return std::string();
    buf.resize(len);
    return wideToUtf8(buf);
}

int runWindowsUnregister(const std::string& appId) {
    const std::string hostName = defaultNativeHostName(appId);
    const std::string ownerPath = normalizeWindowsPath(getCurrentExecutablePathUtf8());
    if (ownerPath.empty()) return 0;

    const std::vector<std::wstring> regPaths = {
        utf8ToWide("Software\\Google\\Chrome\\NativeMessagingHosts\\" + hostName),
        utf8ToWide("Software\\Microsoft\\Edge\\NativeMessagingHosts\\" + hostName),
        utf8ToWide("Software\\Chromium\\NativeMessagingHosts\\" + hostName),
        utf8ToWide("Software\\BraveSoftware\\Brave\\NativeMessagingHosts\\" + hostName),
        utf8ToWide("Software\\Mozilla\\NativeMessagingHosts\\" + hostName),
    };

    for (const std::wstring& regPath : regPaths) {
        HKEY key = nullptr;
        if (RegOpenKeyExW(HKEY_CURRENT_USER, regPath.c_str(), 0, KEY_READ, &key) !=
            ERROR_SUCCESS) {
            continue;
        }
        DWORD type = 0;
        DWORD sizeBytes = 0;
        std::string manifestPath;
        if (RegQueryValueExW(key, nullptr, nullptr, &type, nullptr, &sizeBytes) ==
                ERROR_SUCCESS &&
            (type == REG_SZ || type == REG_EXPAND_SZ) && sizeBytes > 0) {
            std::wstring value(sizeBytes / sizeof(wchar_t) + 1, L'\0');
            DWORD actualBytes = static_cast<DWORD>(value.size() * sizeof(wchar_t));
            if (RegQueryValueExW(key, nullptr, nullptr, &type,
                                 reinterpret_cast<LPBYTE>(value.data()),
                                 &actualBytes) == ERROR_SUCCESS) {
                const size_t wcharCount = actualBytes / sizeof(wchar_t);
                value.resize(wcharCount);
                while (!value.empty() && value.back() == L'\0') value.pop_back();
                manifestPath = wideToUtf8(value);
            }
        }
        RegCloseKey(key);

        if (manifestPath.empty()) continue;
        const auto manifestText = readTextFile(manifestPath);
        if (!manifestText.has_value()) continue;
        const auto parsed = parseJson(*manifestText);
        if (!parsed.has_value() || parsed->type != JsonValue::Type::Object) continue;
        const auto name = parsed->getString("name");
        const auto path = parsed->getString("path");
        if (!name.has_value() || !path.has_value() || *name != hostName) continue;
        if (normalizeWindowsPath(*path) != ownerPath) continue;

        if (RegDeleteKeyW(HKEY_CURRENT_USER, regPath.c_str()) == ERROR_SUCCESS) {
            DeleteFileW(utf8ToWide(manifestPath).c_str());
        }
    }
    return 0;
}
#endif
#ifdef __APPLE__
struct MacOSBundleContext {
    std::string rawExecutablePath;
    std::string realExecutablePath;
    bool usesAppGroup = false;
    std::optional<std::string> appGroupStatePath;
};

std::string resolveMacOSInfoString(NSBundle* bundle, const char* key) {
    if (bundle == nil || key == nullptr || key[0] == '\0') {
        return std::string();
    }
    NSString* nsKey = [NSString stringWithUTF8String:key];
    if (nsKey == nil) {
        return std::string();
    }
    id value = [bundle objectForInfoDictionaryKey:nsKey];
    if (value == nil) {
        return std::string();
    }
    NSString* text = [value isKindOfClass:[NSString class]]
                         ? static_cast<NSString*>(value)
                         : [value description];
    if (text == nil) {
        return std::string();
    }
    const char* utf8 = [text UTF8String];
    return utf8 ? trim(std::string(utf8)) : std::string();
}

MacOSBundleContext resolveMacOSBundleContext() {
    MacOSBundleContext ctx;
    uint32_t size = 0;
    _NSGetExecutablePath(nullptr, &size);
    if (size > 0) {
        std::string raw(size, '\0');
        if (_NSGetExecutablePath(raw.data(), &size) == 0) {
            raw.resize(std::strlen(raw.c_str()));
            ctx.rawExecutablePath = raw;
            char resolved[PATH_MAX];
            if (realpath(raw.c_str(), resolved) != nullptr) {
                ctx.realExecutablePath = resolved;
            } else {
                ctx.realExecutablePath = raw;
            }
        }
    }

    const std::string& execPath =
        ctx.realExecutablePath.empty() ? ctx.rawExecutablePath : ctx.realExecutablePath;
    if (execPath.empty()) {
        return ctx;
    }

    const auto [execDir, _execName] = splitParentAndName(execPath);
    const std::string suffix = "/Contents/MacOS";
    if (execDir.size() <= suffix.size() ||
        execDir.compare(execDir.size() - suffix.size(), suffix.size(), suffix) != 0) {
        return ctx;
    }

#if defined(LOCAL_APP_BRIDGE_MACOS_APP_GROUP_INFO_KEY) || \
    defined(LOCAL_APP_BRIDGE_MACOS_SANDBOX_INFO_KEY)
    const std::string bundlePath = execDir.substr(0, execDir.size() - suffix.size());
    @autoreleasepool {
        NSString* nsBundlePath = [NSString stringWithUTF8String:bundlePath.c_str()];
        NSBundle* bundle = nsBundlePath ? [NSBundle bundleWithPath:nsBundlePath] : nil;
        if (bundle == nil) {
            ctx.usesAppGroup = true;
            return ctx;
        }
        std::string group;
#ifdef LOCAL_APP_BRIDGE_MACOS_APP_GROUP_INFO_KEY
        group = resolveMacOSInfoString(bundle, LOCAL_APP_BRIDGE_MACOS_APP_GROUP_INFO_KEY);
#endif
        bool sandboxed = false;
#ifdef LOCAL_APP_BRIDGE_MACOS_SANDBOX_INFO_KEY
        sandboxed = resolveMacOSInfoString(bundle, LOCAL_APP_BRIDGE_MACOS_SANDBOX_INFO_KEY) == "YES";
#endif
        if (group.empty()) {
            ctx.usesAppGroup = sandboxed;
            return ctx;
        }
        ctx.usesAppGroup = true;
        NSString* nsGroup = [NSString stringWithUTF8String:group.c_str()];
        NSURL* container = nsGroup
                               ? [[NSFileManager defaultManager]
                                     containerURLForSecurityApplicationGroupIdentifier:nsGroup]
                               : nil;
        NSString* containerPath = container ? [container path] : nil;
        if (containerPath != nil && [containerPath UTF8String] != nullptr) {
            std::string path([containerPath UTF8String]);
            if (!path.empty() && path.back() != '/') {
                path.push_back('/');
            }
            ctx.appGroupStatePath = path + "extension-bridge/native-host-state.json";
        }
    }
#endif
    return ctx;
}

int runMacOSUnregister(const std::string& appId, const MacOSBundleContext& ctx) {
    if (ctx.usesAppGroup) {
        std::fprintf(stderr, "This command requires a direct macOS installation.\n");
        return 78;
    }

    const std::string hostName = defaultNativeHostName(appId);
    const std::string home = resolveUnsandboxedHome();
    if (home.empty()) {
        return 0;
    }

    const std::string support = home + "/Library/Application Support/";
    const std::string manifest = "/NativeMessagingHosts/" + hostName + ".json";
    const std::vector<std::pair<std::string, std::string>> targets = {
        {"chrome", support + "Google/Chrome" + manifest},
        {"edge", support + "Microsoft Edge" + manifest},
        {"chromium", support + "Chromium" + manifest},
        {"brave", support + "BraveSoftware/Brave-Browser" + manifest},
        {"vivaldi", support + "Vivaldi" + manifest},
        {"opera", support + "com.operasoftware.Opera" + manifest},
        {"arc", support + "Arc/User Data" + manifest},
        {"firefox", support + "Mozilla" + manifest},
    };

    std::vector<std::string> failed;
    for (const auto& [browserName, manifestPath] : targets) {
        struct stat st{};
        if (lstat(manifestPath.c_str(), &st) != 0) {
            continue;
        }
        if (!S_ISREG(st.st_mode)) {
            continue;
        }
        const auto text = readTextFile(manifestPath);
        if (!text.has_value()) {
            failed.push_back(browserName);
            continue;
        }
        const auto parsed = parseJson(*text);
        if (!parsed.has_value() || parsed->type != JsonValue::Type::Object) {
            continue;
        }
        const auto name = parsed->getString("name");
        const auto path = parsed->getString("path");
        if (!name.has_value() || !path.has_value() || *name != hostName) {
            continue;
        }
        const bool ownsPath =
            (!ctx.realExecutablePath.empty() && *path == ctx.realExecutablePath) ||
            (!ctx.rawExecutablePath.empty() && *path == ctx.rawExecutablePath);
        if (!ownsPath) {
            continue;
        }
        if (unlink(manifestPath.c_str()) != 0) {
            failed.push_back(browserName);
        }
    }

    if (!failed.empty()) {
        std::string joined;
        for (size_t i = 0; i < failed.size(); ++i) {
            if (i > 0) joined += ", ";
            joined += failed[i];
        }
        std::fprintf(
            stderr,
            "Native Messaging registration cleanup failed for %s.\n",
            joined.c_str());
        return 74;
    }
    return 0;
}
#endif

// -----------------------------------------------------------------------------
// Native Messaging Framing (stdio)
// -----------------------------------------------------------------------------

bool readExact(void* dst, size_t count) {
    auto* ptr = static_cast<unsigned char*>(dst);
    size_t readTotal = 0;
    while (readTotal < count) {
        const size_t n = std::fread(ptr + readTotal, 1, count - readTotal, stdin);
        if (n == 0) return false;
        readTotal += n;
    }
    return true;
}

std::optional<std::string> readNativeMessage() {
    uint8_t header[4];
    const size_t first = std::fread(header, 1, 1, stdin);
    if (first == 0) return std::nullopt;  // clean EOF
    if (!readExact(header + 1, 3)) return std::nullopt;

    const uint32_t length = static_cast<uint32_t>(header[0]) |
                            (static_cast<uint32_t>(header[1]) << 8) |
                            (static_cast<uint32_t>(header[2]) << 16) |
                            (static_cast<uint32_t>(header[3]) << 24);
    if (length == 0 || length > kMaxMessageBytes) {
        return std::nullopt;
    }
    std::string body(length, '\0');
    if (!readExact(body.data(), length)) return std::nullopt;
    return body;
}

void writeNativeMessage(const std::string& jsonBody) {
    if (jsonBody.size() > kMaxMessageBytes) return;
    const uint32_t len = static_cast<uint32_t>(jsonBody.size());
    const uint8_t header[4] = {
        static_cast<uint8_t>(len & 0xFFu),
        static_cast<uint8_t>((len >> 8) & 0xFFu),
        static_cast<uint8_t>((len >> 16) & 0xFFu),
        static_cast<uint8_t>((len >> 24) & 0xFFu),
    };
    std::lock_guard<std::mutex> lock(g_stdout_mutex);
    std::fwrite(header, 1, 4, stdout);
    std::fwrite(jsonBody.data(), 1, jsonBody.size(), stdout);
    std::fflush(stdout);
}

// -----------------------------------------------------------------------------
// Loopback HTTP GET 127.0.0.1:<port>/server-info
// -----------------------------------------------------------------------------

std::optional<std::string> decodeChunkedBody(const std::string& raw) {
    std::string decoded;
    size_t pos = 0;
    while (pos < raw.size()) {
        size_t lineEnd = raw.find("\r\n", pos);
        size_t delimLen = 2;
        if (lineEnd == std::string::npos) {
            lineEnd = raw.find('\n', pos);
            delimLen = 1;
        }
        if (lineEnd == std::string::npos) return std::nullopt;
        std::string sizeHex = raw.substr(pos, lineEnd - pos);
        const size_t semi = sizeHex.find(';');
        if (semi != std::string::npos) sizeHex = sizeHex.substr(0, semi);
        sizeHex = trim(sizeHex);
        if (sizeHex.empty()) return std::nullopt;
        size_t chunkSize = 0;
        try {
            chunkSize = std::stoull(sizeHex, nullptr, 16);
        } catch (...) {
            return std::nullopt;
        }
        pos = lineEnd + delimLen;
        if (chunkSize == 0) {
            return decoded;
        }
        if (pos + chunkSize > raw.size()) return std::nullopt;
        decoded.append(raw, pos, chunkSize);
        pos += chunkSize;
        if (pos + 2 <= raw.size() && raw[pos] == '\r' && raw[pos + 1] == '\n') {
            pos += 2;
        } else if (pos < raw.size() && raw[pos] == '\n') {
            pos += 1;
        }
    }
    return decoded;
}

std::optional<std::string> httpGetLoopbackServerInfo(int port) {
    if (port < 1 || port > 65535) return std::nullopt;

#ifdef _WIN32
    SOCKET sock = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (sock == INVALID_SOCKET) return std::nullopt;
    auto closeSock = [&]() { closesocket(sock); };

    u_long nonBlocking = 1;
    if (ioctlsocket(sock, FIONBIO, &nonBlocking) != 0) {
        closeSock();
        return std::nullopt;
    }

    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(static_cast<uint16_t>(port));
    inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr);

    int rc = connect(sock, reinterpret_cast<const sockaddr*>(&addr), sizeof(addr));
    if (rc == SOCKET_ERROR) {
        const int err = WSAGetLastError();
        if (err != WSAEWOULDBLOCK && err != WSAEINPROGRESS) {
            closeSock();
            return std::nullopt;
        }
        fd_set wfds;
        FD_ZERO(&wfds);
        FD_SET(sock, &wfds);
        timeval tv{};
        tv.tv_sec = kHttpTimeoutMs / 1000;
        tv.tv_usec = (kHttpTimeoutMs % 1000) * 1000;
        if (select(0, nullptr, &wfds, nullptr, &tv) <= 0) {
            closeSock();
            return std::nullopt;
        }
        int soErr = 0;
        int soLen = sizeof(soErr);
        if (getsockopt(sock, SOL_SOCKET, SO_ERROR,
                       reinterpret_cast<char*>(&soErr), &soLen) != 0 ||
            soErr != 0) {
            closeSock();
            return std::nullopt;
        }
    }

    nonBlocking = 0;
    ioctlsocket(sock, FIONBIO, &nonBlocking);
    DWORD timeoutMs = static_cast<DWORD>(kHttpTimeoutMs);
    setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO,
               reinterpret_cast<const char*>(&timeoutMs), sizeof(timeoutMs));
    setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO,
               reinterpret_cast<const char*>(&timeoutMs), sizeof(timeoutMs));
#else
    int sock = socket(AF_INET, SOCK_STREAM, 0);
    if (sock < 0) return std::nullopt;
    auto closeSock = [&]() { close(sock); };

    const int flags = fcntl(sock, F_GETFL, 0);
    if (flags < 0 || fcntl(sock, F_SETFL, flags | O_NONBLOCK) != 0) {
        closeSock();
        return std::nullopt;
    }

    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(static_cast<uint16_t>(port));
    inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr);

    int rc = connect(sock, reinterpret_cast<const sockaddr*>(&addr), sizeof(addr));
    if (rc < 0) {
        if (errno != EINPROGRESS) {
            closeSock();
            return std::nullopt;
        }
        pollfd pfd{};
        pfd.fd = sock;
        pfd.events = POLLOUT;
        const int pr = poll(&pfd, 1, kHttpTimeoutMs);
        if (pr <= 0) {
            closeSock();
            return std::nullopt;
        }
        int soErr = 0;
        socklen_t soLen = sizeof(soErr);
        if (getsockopt(sock, SOL_SOCKET, SO_ERROR, &soErr, &soLen) != 0 ||
            soErr != 0) {
            closeSock();
            return std::nullopt;
        }
    }

    if (fcntl(sock, F_SETFL, flags) != 0) {
        closeSock();
        return std::nullopt;
    }
    timeval tv{};
    tv.tv_sec = kHttpTimeoutMs / 1000;
    tv.tv_usec = (kHttpTimeoutMs % 1000) * 1000;
    setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
#endif

    const std::string request =
        "GET /server-info HTTP/1.1\r\n"
        "Host: 127.0.0.1:" + std::to_string(port) + "\r\n"
        "Accept: application/json\r\n"
        "Connection: close\r\n\r\n";

    size_t sentTotal = 0;
    while (sentTotal < request.size()) {
        const auto n = send(sock, request.data() + sentTotal,
                            static_cast<int>(request.size() - sentTotal), 0);
        if (n <= 0) {
            closeSock();
            return std::nullopt;
        }
        sentTotal += static_cast<size_t>(n);
    }

    std::string rawResponse;
    char buf[4096];
    while (rawResponse.size() < kMaxMessageBytes) {
        const auto n = recv(sock, buf, sizeof(buf), 0);
        if (n <= 0) break;
        rawResponse.append(buf, static_cast<size_t>(n));
    }
    closeSock();

    size_t headerEnd = rawResponse.find("\r\n\r\n");
    size_t sepLen = 4;
    if (headerEnd == std::string::npos) {
        headerEnd = rawResponse.find("\n\n");
        sepLen = 2;
    }
    if (headerEnd == std::string::npos) return std::nullopt;

    const std::string headers = rawResponse.substr(0, headerEnd);
    std::string body = rawResponse.substr(headerEnd + sepLen);

    const size_t firstLineEnd = headers.find('\n');
    const std::string statusLine =
        firstLineEnd == std::string::npos ? headers : headers.substr(0, firstLineEnd);
    if (statusLine.find(" 200") == std::string::npos) {
        return std::nullopt;
    }

    if (toLowerAscii(headers).find("transfer-encoding: chunked") != std::string::npos) {
        auto decoded = decodeChunkedBody(body);
        if (!decoded.has_value()) return std::nullopt;
        body = std::move(*decoded);
    }

    return trim(body);
}

// -----------------------------------------------------------------------------
// State Evaluation & Push Deduplication
// -----------------------------------------------------------------------------

struct ServerEvaluation {
    bool available = false;
    std::string error = "app_not_running";
    int port = 0;
    std::string serverId;
    std::string publicKeyFingerprint;
    std::string updatedAt;
    std::string rawServerInfoJson;
};

struct BroadcastSnapshot {
    bool initialized = false;
    bool available = false;
    int port = 0;
    std::string serverId;
    std::string publicKeyFingerprint;
    std::string updatedAt;
};

bool sleepInterruptibleMs(int ms, const std::atomic<bool>& stopFlag) {
    constexpr int stepMs = 10;
    int elapsed = 0;
    while (elapsed < ms) {
        if (stopFlag.load()) return false;
        const int chunk = std::min(stepMs, ms - elapsed);
        std::this_thread::sleep_for(std::chrono::milliseconds(chunk));
        elapsed += chunk;
    }
    return !stopFlag.load();
}

ServerEvaluation evaluateServerState(const std::string& stateFilePath,
                                     const std::string& expectedAppId,
                                     bool retryConnects,
                                     const std::atomic<bool>& stopFlag) {
    ServerEvaluation eval;
    const auto stateText = readTextFile(stateFilePath);
    if (!stateText.has_value()) {
        eval.error = "app_not_running";
        return eval;
    }
    const auto stateJson = parseJson(*stateText);
    if (!stateJson.has_value() || stateJson->type != JsonValue::Type::Object) {
        eval.error = "app_not_running";
        return eval;
    }

    const bool running = stateJson->getBool("running").value_or(false);
    const auto portOpt = stateJson->getInt("port");
    if (!running || !portOpt.has_value() || *portOpt < 1 || *portOpt > 65535) {
        eval.error = "app_not_running";
        return eval;
    }

    const std::string stateAppId =
        stateJson->getFirstNonEmptyString({"app_id", "appId"}).value_or(expectedAppId);
    if (stateAppId != expectedAppId) {
        eval.error = "server_info_unavailable";
        return eval;
    }

    const int port = static_cast<int>(*portOpt);
    const std::vector<int> retryDelays = retryConnects ? std::vector<int>{0, 50, 150}
                                                       : std::vector<int>{0};

    std::optional<std::string> body;
    for (size_t attempt = 0; attempt < retryDelays.size(); ++attempt) {
        if (retryDelays[attempt] > 0 &&
            !sleepInterruptibleMs(retryDelays[attempt], stopFlag)) {
            eval.error = "server_info_unavailable";
            return eval;
        }
        body = httpGetLoopbackServerInfo(port);
        if (body.has_value()) break;
    }

    if (!body.has_value()) {
        eval.error = "server_info_unavailable";
        return eval;
    }

    const auto infoJson = parseJson(*body);
    if (!infoJson.has_value() || infoJson->type != JsonValue::Type::Object) {
        eval.error = "server_info_unavailable";
        return eval;
    }

    const auto infoAppId = infoJson->getFirstNonEmptyString({"app_id", "appId"});
    if (!infoAppId.has_value() || *infoAppId != expectedAppId) {
        eval.error = "server_info_unavailable";
        return eval;
    }

    eval.available = true;
    eval.error.clear();
    eval.port = port;
    eval.serverId = infoJson->getFirstNonEmptyString(
                                {"server_id", "serverId", "instance_id", "instanceId"})
                        .value_or("");
    eval.publicKeyFingerprint =
        infoJson->getFirstNonEmptyString({
            "public_key_fingerprint",
            "publicKeyFingerprint",
            "server_public_key_fingerprint",
            "serverPublicKeyFingerprint",
        }).value_or("");
    eval.updatedAt = stateJson->getFirstNonEmptyString({"updated_at", "updatedAt"})
                         .value_or("");
    eval.rawServerInfoJson = *body;
    return eval;
}

std::string buildReplyJson(const std::string& id,
                           bool success,
                           const std::string& dataRawJson,
                           const std::string& error) {
    std::ostringstream oss;
    oss << '{';
    if (!id.empty()) {
        oss << "\"id\":\"" << jsonEscape(id) << "\",";
    }
    oss << "\"success\":" << (success ? "true" : "false") << ',';
    oss << "\"data\":" << (dataRawJson.empty() ? "{}" : dataRawJson) << ',';
    if (!error.empty()) {
        oss << "\"error\":\"" << jsonEscape(error) << "\",";
    }
    oss << "\"timestamp\":\"" << iso8601UtcNow() << '\"';
    oss << '}';
    return oss.str();
}

std::string buildEventJson(const std::string& type, const std::string& dataRawJson) {
    std::ostringstream oss;
    oss << '{'
        << "\"type\":\"" << jsonEscape(type) << "\","
        << "\"data\":" << (dataRawJson.empty() ? "{}" : dataRawJson) << ','
        << "\"timestamp\":\"" << iso8601UtcNow() << '\"'
        << '}';
    return oss.str();
}

// -----------------------------------------------------------------------------
// Cross-Platform Directory Watcher (macOS kqueue / Windows ReadDirectoryChangesW / Linux inotify)
// -----------------------------------------------------------------------------

class StateWatcher {
public:
    StateWatcher(std::string stateFilePath, std::string expectedAppId)
        : stateFilePath_(std::move(stateFilePath)),
          expectedAppId_(std::move(expectedAppId)) {
#ifdef _WIN32
        stopEvent_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
#else
        if (pipe(wakePipe_) == 0) {
            fcntl(wakePipe_[0], F_SETFL, O_NONBLOCK);
            fcntl(wakePipe_[1], F_SETFL, O_NONBLOCK);
        }
#endif
    }

    ~StateWatcher() { stop(); }

    void subscribe(const std::string& id) {
        std::lock_guard<std::mutex> lock(stateMutex_);
        writeNativeMessage(buildReplyJson(id, true, "{\"subscribed\":true}", ""));

        const ServerEvaluation eval =
            evaluateServerState(stateFilePath_, expectedAppId_, false, stopFlag_);
        publishEvaluationLocked(eval, true);

        if (!started_) {
            started_ = true;
            thread_ = std::thread([this]() { runLoop(); });
        }
    }

    void stop() {
        stopFlag_.store(true);
#ifdef _WIN32
        if (stopEvent_ != nullptr) {
            SetEvent(stopEvent_);
        }
#else
        if (wakePipe_[1] >= 0) {
            const char byte = 1;
            const auto ignored = write(wakePipe_[1], &byte, 1);
            (void)ignored;
        }
#endif
        if (thread_.joinable()) {
            thread_.join();
        }
#ifdef _WIN32
        if (stopEvent_ != nullptr) {
            CloseHandle(stopEvent_);
            stopEvent_ = nullptr;
        }
#else
        if (wakePipe_[0] >= 0) {
            close(wakePipe_[0]);
            wakePipe_[0] = -1;
        }
        if (wakePipe_[1] >= 0) {
            close(wakePipe_[1]);
            wakePipe_[1] = -1;
        }
#endif
    }

private:
    std::string stateFilePath_;
    std::string expectedAppId_;
    std::atomic<bool> stopFlag_{false};
    std::mutex stateMutex_;
    BroadcastSnapshot lastBroadcast_;
    bool started_ = false;
    std::thread thread_;

#ifdef _WIN32
    HANDLE stopEvent_ = nullptr;
#else
    int wakePipe_[2]{-1, -1};
#endif

    void publishEvaluationLocked(const ServerEvaluation& eval, bool forcePublish) {
        if (eval.available) {
            const bool changed =
                forcePublish ||
                !lastBroadcast_.initialized ||
                !lastBroadcast_.available ||
                eval.port != lastBroadcast_.port ||
                eval.serverId != lastBroadcast_.serverId ||
                eval.publicKeyFingerprint != lastBroadcast_.publicKeyFingerprint ||
                eval.updatedAt != lastBroadcast_.updatedAt;
            if (!changed) return;

            lastBroadcast_.initialized = true;
            lastBroadcast_.available = true;
            lastBroadcast_.port = eval.port;
            lastBroadcast_.serverId = eval.serverId;
            lastBroadcast_.publicKeyFingerprint = eval.publicKeyFingerprint;
            lastBroadcast_.updatedAt = eval.updatedAt;
            writeNativeMessage(buildEventJson("server_ready", eval.rawServerInfoJson));
            return;
        }

        const bool changed =
            forcePublish ||
            !lastBroadcast_.initialized ||
            lastBroadcast_.available;
        if (!changed) return;

        lastBroadcast_.initialized = true;
        lastBroadcast_.available = false;
        lastBroadcast_.port = 0;
        lastBroadcast_.serverId.clear();
        lastBroadcast_.publicKeyFingerprint.clear();
        lastBroadcast_.updatedAt.clear();
        writeNativeMessage(buildEventJson(
            "server_unavailable",
            "{\"reason\":\"" + jsonEscape(eval.error) + "\"}"));
    }

    void processDirectoryChange() {
        const ServerEvaluation eval =
            evaluateServerState(stateFilePath_, expectedAppId_, true, stopFlag_);
        if (stopFlag_.load()) return;
        std::lock_guard<std::mutex> lock(stateMutex_);
        publishEvaluationLocked(eval, false);
    }

#ifdef _WIN32
    void runLoop() {
        const auto [parentDir, _targetName] = splitParentAndName(stateFilePath_);
        ensureDirectoriesExist(parentDir);

        HANDLE dirHandle = CreateFileW(
            utf8ToWide(parentDir).c_str(),
            FILE_LIST_DIRECTORY,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            nullptr,
            OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OVERLAPPED,
            nullptr);
        if (dirHandle == INVALID_HANDLE_VALUE) {
            runFallbackPollingLoop();
            return;
        }

        HANDLE ioEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
        if (ioEvent == nullptr) {
            CloseHandle(dirHandle);
            runFallbackPollingLoop();
            return;
        }

        std::vector<uint8_t> buffer(16384);
        while (!stopFlag_.load()) {
            ResetEvent(ioEvent);
            OVERLAPPED overlapped{};
            overlapped.hEvent = ioEvent;
            DWORD bytesReturned = 0;
            const BOOL ok = ReadDirectoryChangesW(
                dirHandle,
                buffer.data(),
                static_cast<DWORD>(buffer.size()),
                FALSE,
                FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_LAST_WRITE |
                    FILE_NOTIFY_CHANGE_SIZE,
                &bytesReturned,
                &overlapped,
                nullptr);
            if (!ok && GetLastError() != ERROR_IO_PENDING) {
                if (WaitForSingleObject(stopEvent_, 200) == WAIT_OBJECT_0) break;
                continue;
            }

            HANDLE handles[2] = {stopEvent_, ioEvent};
            const DWORD waitRes = WaitForMultipleObjects(2, handles, FALSE, INFINITE);
            if (waitRes == WAIT_OBJECT_0 || stopFlag_.load()) {
                CancelIo(dirHandle);
                break;
            }
            if (waitRes != WAIT_OBJECT_0 + 1) continue;

            if (!GetOverlappedResult(dirHandle, &overlapped, &bytesReturned, FALSE)) {
                continue;
            }

            // Debounce rapid consecutive file operations.
            if (WaitForSingleObject(stopEvent_, kWatchDebounceMs) == WAIT_OBJECT_0) {
                break;
            }
            processDirectoryChange();
        }

        CloseHandle(ioEvent);
        CloseHandle(dirHandle);
    }
#elif defined(__APPLE__)
    void runLoop() {
        const auto [parentDir, _targetName] = splitParentAndName(stateFilePath_);
        ensureDirectoriesExist(parentDir);

        int dirFd = open(parentDir.c_str(), O_EVTONLY);
        int kq = kqueue();
        if (dirFd < 0 || kq < 0) {
            if (dirFd >= 0) close(dirFd);
            if (kq >= 0) close(kq);
            runFallbackPollingLoop();
            return;
        }

        struct kevent changes[2];
        EV_SET(&changes[0], static_cast<uintptr_t>(dirFd), EVFILT_VNODE,
               EV_ADD | EV_CLEAR,
               NOTE_WRITE | NOTE_RENAME | NOTE_DELETE | NOTE_EXTEND | NOTE_ATTRIB |
                   NOTE_LINK,
               0, nullptr);
        EV_SET(&changes[1], static_cast<uintptr_t>(wakePipe_[0]), EVFILT_READ,
               EV_ADD | EV_CLEAR, 0, 0, nullptr);
        if (kevent(kq, changes, 2, nullptr, 0, nullptr) < 0) {
            close(kq);
            close(dirFd);
            runFallbackPollingLoop();
            return;
        }

        while (!stopFlag_.load()) {
            struct kevent events[8];
            const int n = kevent(kq, nullptr, 0, events, 8, nullptr);
            if (n < 0) {
                if (errno == EINTR) continue;
                break;
            }
            bool shouldExit = false;
            bool fsEvent = false;
            for (int i = 0; i < n; ++i) {
                if (events[i].ident == static_cast<uintptr_t>(wakePipe_[0])) {
                    shouldExit = true;
                } else if (events[i].ident == static_cast<uintptr_t>(dirFd)) {
                    fsEvent = true;
                }
            }
            if (shouldExit || stopFlag_.load()) break;
            if (!fsEvent) continue;

            // Debounce bursty atomic rename operations without blocking shutdown.
            const auto deadline =
                std::chrono::steady_clock::now() +
                std::chrono::milliseconds(kWatchMaxDebounceMs);
            while (!stopFlag_.load()) {
                const auto now = std::chrono::steady_clock::now();
                if (now >= deadline) break;
                const int remainingMs = static_cast<int>(
                    std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now)
                        .count());
                const int waitMs = std::min(kWatchDebounceMs, remainingMs);
                timespec ts{};
                ts.tv_sec = waitMs / 1000;
                ts.tv_nsec = static_cast<long>(waitMs % 1000) * 1000000L;
                const int dn = kevent(kq, nullptr, 0, events, 8, &ts);
                if (dn == 0) break;  // Quiet window elapsed.
                if (dn < 0) {
                    if (errno == EINTR) continue;
                    break;
                }
                for (int i = 0; i < dn; ++i) {
                    if (events[i].ident == static_cast<uintptr_t>(wakePipe_[0])) {
                        shouldExit = true;
                    }
                }
                if (shouldExit || stopFlag_.load()) break;
            }
            if (shouldExit || stopFlag_.load()) break;
            processDirectoryChange();
        }

        close(kq);
        close(dirFd);
    }
#elif defined(__linux__)
    void runLoop() {
        const auto [parentDir, _targetName] = splitParentAndName(stateFilePath_);
        ensureDirectoriesExist(parentDir);

        int inotifyFd = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
        if (inotifyFd < 0) {
            runFallbackPollingLoop();
            return;
        }
        int wd = inotify_add_watch(
            inotifyFd, parentDir.c_str(),
            IN_CLOSE_WRITE | IN_MOVED_TO | IN_CREATE | IN_DELETE | IN_MOVED_FROM);
        if (wd < 0) {
            close(inotifyFd);
            runFallbackPollingLoop();
            return;
        }

        while (!stopFlag_.load()) {
            pollfd pfds[2]{};
            pfds[0].fd = wakePipe_[0];
            pfds[0].events = POLLIN;
            pfds[1].fd = inotifyFd;
            pfds[1].events = POLLIN;
            const int pr = poll(pfds, 2, -1);
            if (pr < 0) {
                if (errno == EINTR) continue;
                break;
            }
            if ((pfds[0].revents & POLLIN) != 0 || stopFlag_.load()) break;
            if ((pfds[1].revents & POLLIN) == 0) continue;

            char drain[4096];
            while (read(inotifyFd, drain, sizeof(drain)) > 0) {}

            const auto deadline =
                std::chrono::steady_clock::now() +
                std::chrono::milliseconds(kWatchMaxDebounceMs);
            while (!stopFlag_.load()) {
                const auto now = std::chrono::steady_clock::now();
                if (now >= deadline) break;
                const int remainingMs = static_cast<int>(
                    std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now)
                        .count());
                const int waitMs = std::min(kWatchDebounceMs, remainingMs);
                const int dr = poll(pfds, 2, waitMs);
                if (dr == 0) break;
                if (dr < 0) {
                    if (errno == EINTR) continue;
                    break;
                }
                if ((pfds[0].revents & POLLIN) != 0) {
                    stopFlag_.store(true);
                    break;
                }
                while (read(inotifyFd, drain, sizeof(drain)) > 0) {}
            }
            if (stopFlag_.load()) break;
            processDirectoryChange();
        }

        inotify_rm_watch(inotifyFd, wd);
        close(inotifyFd);
    }
#else
    void runLoop() { runFallbackPollingLoop(); }
#endif

    void runFallbackPollingLoop() {
        while (!stopFlag_.load()) {
            if (!sleepInterruptibleMs(500, stopFlag_)) break;
            processDirectoryChange();
        }
    }
};

}  // namespace

int main(int argc, char* argv[]) {
#ifdef _WIN32
    _setmode(_fileno(stdin), _O_BINARY);
    _setmode(_fileno(stdout), _O_BINARY);
    WSADATA wsaData{};
    WSAStartup(MAKEWORD(2, 2), &wsaData);
#else
    signal(SIGPIPE, SIG_IGN);
#endif

    const std::string appId = resolveAppId();

#ifdef _WIN32
    if (argc == 2 && std::strcmp(argv[1], "--unregister-owned-installation") == 0) {
        const int exitCode = runWindowsUnregister(appId);
        WSACleanup();
        return exitCode;
    }
#elif defined(__APPLE__)
    const MacOSBundleContext macCtx = resolveMacOSBundleContext();
    if (argc == 2 && std::strcmp(argv[1], "--unregister-owned-installation") == 0) {
        return runMacOSUnregister(appId, macCtx);
    }
#endif

    std::string stateFilePath;
#ifdef __APPLE__
    if (macCtx.usesAppGroup) {
        if (!macCtx.appGroupStatePath.has_value() || macCtx.appGroupStatePath->empty()) {
            std::fprintf(stderr, "The Native Messaging App Group is unavailable.\n");
            return 78;
        }
        stateFilePath = *macCtx.appGroupStatePath;
    } else {
        stateFilePath = resolveStateFilePath(argc, argv, appId);
    }
#else
    stateFilePath = resolveStateFilePath(argc, argv, appId);
#endif
    StateWatcher watcher(stateFilePath, appId);
    std::atomic<bool> directStopFlag{false};

    while (const auto messageRaw = readNativeMessage()) {
        const auto parsed = parseJson(*messageRaw);
        if (!parsed.has_value() || parsed->type != JsonValue::Type::Object) {
            writeNativeMessage(buildReplyJson("", false, "{}", "invalid_message"));
            continue;
        }

        const std::string id = parsed->getString("id").value_or("");
        const std::string type = parsed->getString("type").value_or("");

        if (type == "ping") {
            writeNativeMessage(buildReplyJson(id, true, "{\"status\":\"ok\"}", ""));
        } else if (type == "server_info" || type == "SERVER_INFO") {
            const ServerEvaluation eval =
                evaluateServerState(stateFilePath, appId, false, directStopFlag);
            if (eval.available) {
                writeNativeMessage(
                    buildReplyJson(id, true, eval.rawServerInfoJson, ""));
            } else {
                writeNativeMessage(
                    buildReplyJson(id, false, "{}", eval.error));
            }
        } else if (type == "subscribe") {
            watcher.subscribe(id);
        } else {
            writeNativeMessage(
                buildReplyJson(id, false, "{}", "unsupported_message"));
        }
    }

    watcher.stop();
#ifdef _WIN32
    WSACleanup();
#endif
    return 0;
}
