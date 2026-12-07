/**
 * Plugins Operations
 */
import * as Server from "lrr-server";
import * as LRR from "lrr-common";
import I18N from "i18n";

const Plugins = {};

Plugins.initializeAll = function () {
    // bind events to DOM
    $(document).on("click.save", "#save", () => Server.saveFormData("#editPluginForm"));
    $(document).on("click.return", "#return", () => { window.location.href = new LRR.ApiURL("/"); });

    $(document).on("click.triggerScript", ".trigger-script-btn", function () {
        const namespace = $(this).data("namespace");
        if (namespace) {
            Server.triggerScript(namespace);
        }
    });

    // Handler for file uploading.
    $("#fileupload").fileupload({
        url: new LRR.ApiURL("/config/plugins/upload").toString(),
        dataType: "json",
        done(e, data) {
            if (data.result?.success) {
                LRR.toast({
                    heading: I18N.PluginUploadSuccess,
                    text: I18N.PluginUploadDesc(LRR.encodeHTML(data.result.name || "")),
                    icon: "info",
                    hideAfter: 10000,
                });
            } else {
                LRR.toast({
                    heading: I18N.PluginUploadError,
                    text: LRR.encodeHTML(data.result?.error || I18N.GenericReponseError),
                    icon: "error",
                    hideAfter: false,
                });
            }
        },
        fail(e, data) {
            LRR.toast({
                heading: I18N.PluginUploadError,
                text: LRR.encodeHTML(data.errorThrown || I18N.GenericReponseError),
                icon: "error",
                hideAfter: false,
            });
        },

    });
};

jQuery(() => {
    Plugins.initializeAll();
});
