#pragma once

#include "webkit_downloads.h"
#include "../shared/callbacks.h"
#include "../shared/navigation_rules.h"
#include <webkit2/webkit2.h>

namespace electrobun {

inline bool isBootstrapDocument(const char* url) {
    return !url || !*url || g_str_equal(url, "about:blank");
}

// Core installs a single native predicate on an empty sandbox. Mutable
// navigation rules can narrow it, but can never replace or bypass it.
class WebKitNavigationGuard {
public:
    void noteLoad(const char* url) {
        if (!isBootstrapDocument(url)) started_ = true;
    }

    void noteHtmlLoad() { started_ = true; }

    uint32_t install(WebKitWebView* page, bool sandbox, DecideNavigationCallback check) {
        if (!check) return 5;
        if (!page) return 6;
        if (!sandbox || started_ || check_ || !isBootstrapDocument(webkit_web_view_get_uri(page)))
            return 2;
        WebKitDownloads::block(page);
        check_ = check;
        return 0;
    }

    bool installed() const { return check_ != nullptr; }

    bool allows(uint32_t id, const char* url, const std::vector<std::string>& rules) const {
        return !check_ || (url && *url && checkNavigationRulesForUrl(rules, url) && check_(id, url));
    }

    // Only the triggering link carries the intended modifier state. Global
    // GDK state may have changed, or belong to an unrelated shortcut.
    static bool controlClick(WebKitNavigationAction* action) {
        return webkit_navigation_action_get_navigation_type(action) == WEBKIT_NAVIGATION_TYPE_LINK_CLICKED &&
            !webkit_navigation_action_is_redirect(action) &&
            (webkit_navigation_action_get_modifiers(action) & GDK_CONTROL_MASK) != 0;
    }

    bool reject(uint32_t id, WebKitPolicyDecision* decision, WebKitPolicyDecisionType type,
                const std::vector<std::string>& rules) const {
        if (!check_) return false;
        if (type == WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION) return true;
        const char* url = nullptr;
        if (type == WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION) {
            // Navigation actions, including redirects, lack a trustworthy
            // main-frame flag. Apply the same restriction to child frames.
            auto* action = webkit_navigation_policy_decision_get_navigation_action(
                WEBKIT_NAVIGATION_POLICY_DECISION(decision));
            if (controlClick(action)) return true;
            url = webkit_uri_request_get_uri(webkit_navigation_action_get_request(action));
        } else if (type == WEBKIT_POLICY_DECISION_TYPE_RESPONSE) {
            auto* response = WEBKIT_RESPONSE_POLICY_DECISION(decision);
            if (!webkit_response_policy_decision_is_main_frame_main_resource(response)) return false;
            url = webkit_uri_response_get_uri(webkit_response_policy_decision_get_response(response));
        } else {
            return true;
        }
        return !allows(id, url, rules);
    }

    // WebKitPermissionRequest does not identify the requesting frame or its
    // origin. Never read or populate a shared permission cache for this API.
    bool askPermission(WebKitWebView* page, bool sandbox, bool media, bool location) const {
        if (installed() || (sandbox && isBootstrapDocument(webkit_web_view_get_uri(page))))
            return false;
        auto* parent = gtk_widget_get_toplevel(GTK_WIDGET(page));
        if (!GTK_IS_WINDOW(parent) || gtk_widget_in_destruction(parent)) return false;
        const char* question = media ? "Allow this page to use your camera or microphone?" :
            location ? "Allow this page to access your location?" :
            "Allow this page's permission request?";
        auto* dialog = gtk_message_dialog_new(GTK_WINDOW(parent), GTK_DIALOG_MODAL,
            GTK_MESSAGE_QUESTION, GTK_BUTTONS_NONE, "%s", question);
        gtk_dialog_add_buttons(GTK_DIALOG(dialog), "Block", GTK_RESPONSE_NO,
                               "Allow", GTK_RESPONSE_YES, nullptr);
        gtk_dialog_set_default_response(GTK_DIALOG(dialog), GTK_RESPONSE_NO);
        const auto result = gtk_dialog_run(GTK_DIALOG(dialog));
        gtk_widget_destroy(dialog);
        return result == GTK_RESPONSE_YES;
    }

private:
    bool started_ = false;
    DecideNavigationCallback check_ = nullptr;
};

} // namespace electrobun
