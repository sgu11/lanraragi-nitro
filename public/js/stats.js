/**
 * Stats Operations
 */
import * as Server from "lrr-server";
import * as LRR from "lrr-common";
import I18N from "i18n";

const Stats = {};

Stats.initializeAll = function () {
    // bind events to DOM
    $(document).on("click.goback", "#goback", () => { window.location.href = new LRR.ApiURL("/"); });

    Server.callAPI("/api/database/stats?minweight=2&hide_excluded_namespaces=true", "GET", null, I18N.TagStatsLoadFailure,
        (data) => {
            $("#statsLoading").hide();
            $("#tagcount").html(data.length);

            // Sort data by weight once before rendering cloud and detailed list
            data.sort((a, b) => b.weight - a.weight);

            // Cap jQCloud to the top 150 tags so large libraries do not freeze layout
            $("#tagCloud").jQCloud(data.slice(0, 150), {
                autoResize: true,
            });

            // Buildup detailed stats in a single DOM insertion
            const ocss = "max-width: 95%; display: flex;";
            const icss = "text-overflow: ellipsis; white-space: nowrap; overflow: hidden; min-width: 0; max-width: 100%;";
            const chunks = data.map((tag) => {
                const namespacedTag = LRR.buildNamespacedTag(tag.namespace, tag.text);
                const url = `${LRR.getTagSearchURL(tag.namespace, tag.text)}`;
                const encodedNamespacedTag = LRR.encodeHTML(namespacedTag);
                return `<a href="${LRR.encodeHTML(url)}" title="${encodedNamespacedTag}" class="${LRR.encodeHTML(tag.namespace)}-tag" style="${ocss}"><span style="${icss}">${encodedNamespacedTag}</span>&nbsp;<b>(${tag.weight})</b></a>`;
            });
            $("#tagList").html(chunks.join(""));

            $("#detailedStats").show();
        },
    );
};

jQuery(() => {
    Stats.initializeAll();
});
