/**
 * Logs Operations
 */
import * as LRR from "lrr-common";
import I18N from "i18n";

const Logs = {};

let selectedType = "general";
let logRequest;

Logs.initializeAll = function () {
    // bind events to DOM
    $(document).on("click.refresh", "#refresh", Logs.refreshLog);
    $(document).on("change.loglines", "#loglines", Logs.refreshLog);
    $(document).on("click.show-general", "#show-general", () => Logs.showLog("general"));
    $(document).on("click.show-shinobu", "#show-shinobu", () => Logs.showLog("shinobu"));
    $(document).on("click.show-plugins", "#show-plugins", () => Logs.showLog("plugins"));
    $(document).on("click.show-mojo", "#show-mojo", () => Logs.showLog("mojo"));
    $(document).on("click.show-redis", "#show-redis", () => Logs.showLog("redis"));
    $(document).on("click.return", "#return", () => { window.location.href = new LRR.ApiURL("/"); });

    Logs.showLog("general");
};

Logs.showLog = async function (type) {
    selectedType = type;
    logRequest?.abort();
    const request = new AbortController();
    logRequest = request;
    const params = new URLSearchParams({ lines: $("#loglines").val() });
    try {
        const response = await fetch(new LRR.ApiURL(`/logs/${type}?${params}`), { signal: request.signal });
        if (!response.ok) throw new Error(`HTTP ${response.status}`);
        const data = await response.text();
        if (request.signal.aborted) return;
        $("#log-container").text(data);
        $("#indicator").text(type);
        $("#log-container").scrollTop($("#log-container").prop("scrollHeight"));
    } catch (error) {
        if (!request.signal.aborted) LRR.showErrorToast(I18N.ServerInfoError, error);
    } finally {
        if (logRequest === request) logRequest = undefined;
    }
};

Logs.refreshLog = function () {
    Logs.showLog(selectedType);
};

jQuery(() => {
    Logs.initializeAll();
});
