// The photo page's uploader (PictureRail.Web.Router, /photos).
//
// Each chosen photo is drawn onto a canvas no larger than the frame's
// screen and sent as a JPEG, one request per photo. The frame then stores
// a few hundred kilobytes instead of a camera original it would have to
// decode on a small CPU, and the photo's location and other metadata
// never leave the phone.
(function () {
  "use strict";

  var form = document.getElementById("upload");
  if (!form) return;

  var input = document.getElementById("files");
  var status = document.getElementById("progress");
  var button = form.querySelector("button");
  var maxEdge = parseInt(form.getAttribute("data-max-edge"), 10) || 1920;
  var token = form.querySelector("input[name=_csrf_token]").value;

  function say(text, failed) {
    status.textContent = text;
    status.className = failed ? "message error" : "message ok";
    status.hidden = false;
  }

  // The browser turns the photo the way its EXIF orientation says when it
  // draws it, so what's sent is upright and carries no orientation.
  function load(file) {
    return new Promise(function (resolve, reject) {
      var url = URL.createObjectURL(file);
      var image = new Image();
      image.onload = function () {
        URL.revokeObjectURL(url);
        resolve(image);
      };
      image.onerror = function () {
        URL.revokeObjectURL(url);
        reject(new Error("not a photo this browser can open"));
      };
      image.src = url;
    });
  }

  function resize(image) {
    var width = image.naturalWidth;
    var height = image.naturalHeight;
    var scale = Math.min(1, maxEdge / Math.max(width, height));
    var canvas = document.createElement("canvas");
    canvas.width = Math.max(1, Math.round(width * scale));
    canvas.height = Math.max(1, Math.round(height * scale));
    var context = canvas.getContext("2d");
    // JPEG has no transparency: a see-through PNG gets a black ground
    context.fillStyle = "#000";
    context.fillRect(0, 0, canvas.width, canvas.height);
    context.drawImage(image, 0, 0, canvas.width, canvas.height);

    return new Promise(function (resolve, reject) {
      canvas.toBlob(
        function (blob) {
          // free the canvas's memory now: phones allow only so much
          canvas.width = canvas.height = 0;
          if (blob) resolve(blob);
          else reject(new Error("couldn't be resized"));
        },
        "image/jpeg",
        0.85
      );
    });
  }

  function send(blob) {
    var body = new FormData();
    body.append("_csrf_token", token);
    body.append("photo", blob, "photo.jpg");

    return fetch(form.action, {
      method: "POST",
      body: body,
      credentials: "same-origin"
    }).then(function (response) {
      if (response.ok) return;
      return response.text().then(function (text) {
        var error = new Error(text || "the frame answered " + response.status);
        // not paired any more, or the page is too old: no photo will do
        error.refused = response.status === 403;
        throw error;
      });
    });
  }

  function upload(files) {
    var sent = 0;
    var failures = [];
    var refused = null;
    var chain = Promise.resolve();

    files.forEach(function (file, index) {
      chain = chain.then(function () {
        if (refused) return;
        say("Sending " + (index + 1) + " of " + files.length + "…");
        return load(file)
          .then(resize)
          .then(send)
          .then(
            function () {
              sent += 1;
            },
            function (error) {
              if (error.refused) refused = error.message;
              else failures.push(file.name + ": " + error.message);
            }
          );
      });
    });

    return chain.then(function () {
      if (refused) {
        say(sent + " of " + files.length + " sent. " + refused, true);
        button.disabled = false;
        return;
      }

      if (failures.length === 0) {
        window.location.reload();
        return;
      }

      say(
        sent + " sent, " + failures.length + " not sent. " + failures.join("; "),
        true
      );
      button.disabled = false;
      input.value = "";
    });
  }

  form.addEventListener("submit", function (event) {
    event.preventDefault();
    var files = Array.prototype.slice.call(input.files || []);

    if (files.length === 0) {
      say("Choose some photos first.", true);
      return;
    }

    button.disabled = true;
    upload(files);
  });
})();
