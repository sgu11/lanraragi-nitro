/**
 * Backup Operations
 */
import * as Server from "lrr-server";
import * as LRR from "lrr-common";
import I18N from "i18n";

let operationInFlight = false;

function beginOperation(status) {
    if (operationInFlight) return false;
    operationInFlight = true;
    $("#do-backup, #fileupload").prop("disabled", true);
    $("#processing").show();
    $("#processing-status").text(status);
    $("#result, #progress-info").empty();
    return true;
}

function finishOperation(message) {
    operationInFlight = false;
    $("#processing").hide();
    $("#do-backup, #fileupload").prop("disabled", false);
    $("#result").text(message);
}

function initializeAll() {
    // bind events to DOM
    $(document).on("click.return", "#return", () => { window.location.href = new LRR.ApiURL("/"); });
    $(document).on("click.do-backup", "#do-backup", startBackup);

    // Handler for file uploading - using API endpoint with formdata
    $("#fileupload").fileupload({
        url: new LRR.ApiURL("/api/database/restore"),
        dataType: "json",
        add(e, data) {
            if (beginOperation(I18N.BackupUploading)) data.submit();
        },
        done(e, data) {
            if (data.result.success === 1) {
                $("#processing-status").text(I18N.BackupRestoring);
                pollJob(data.result.job, false);
            } else {
                finishOperation(data.result.error || I18N.BackupFailed);
            }
        },

        fail() {
            finishOperation(I18N.BackupFailed);
        },

    });
}

async function startBackup() {
    if (!beginOperation(I18N.BackupGenerating)) return;
    try {
        const data = await Server.callAPISilent("/api/database/backup", "POST");
        pollJob(data.job, true);
    } catch (error) {
        finishOperation(`${I18N.BackupFailed}: ${error.message}`);
    }
}

function pollJob(jobId, isBackup) {
    // Check minion job state periodically
    Server.checkJobStatus(
        jobId,
        true,
        (_) => {
            if (isBackup) {
                finishOperation(I18N.BackupComplete);
                window.open(new LRR.ApiURL(`/api/database/backup/${jobId}?format=file`), "_blank");
            } else {
                finishOperation(I18N.BackupRestored);
            }
        },
        (error) => {
            finishOperation(`${I18N.BackupFailed}: ${error.message}`);
        },
        (notes) => {
            // Progress update
            updateProgress(notes);
        },
    );
}

function updateProgress(notes) {
    if (!notes || !notes.status) return;

    let progressText = notes.status + "<br/>";

    if (notes.categories_processed !== undefined && notes.total_categories !== undefined) {
        progressText += `Categories: ${notes.categories_processed}/${notes.total_categories}<br/>`;
    }

    if (notes.tankoubons_processed !== undefined && notes.total_tankoubons !== undefined) {
        progressText += `Tankoubons: ${notes.tankoubons_processed}/${notes.total_tankoubons}<br/>`;
    }

    if (notes.archives_processed !== undefined && notes.total_archives !== undefined) {
        progressText += `Archives: ${notes.archives_processed}/${notes.total_archives}`;
    }

    $("#progress-info").html(progressText);
}

jQuery(() => {
    initializeAll();
});
