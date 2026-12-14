import Foundation

extension APIDataSpec {
    func upgradingSavedPreset(_ preset: DataCardPreset?, state: [String: String]) -> APIDataSpec? {
        guard let preset else { return nil }
        var spec = self
        spec.card = preset
        switch preset.kind {
        case .weather:
            guard spec.isWttrWeather, preset.unitKey == nil,
                  fields.contains(where: { $0.key == preset.primaryKey && $0.unit == nil }) else { return nil }
            return try? spec.migratingLegacyForecast.validated()
        case .currency:
            guard preset.rateKey == nil, state["currencyRateEquation"]?.isEmpty == false,
                  let roles = spec.currencyFields,
                  url == "https://api.frankfurter.dev/v2/rate/{" + roles.from + "}/{" + roles.to + "}",
                  let key = fields.first(where: { $0.pointer == "/rate" })?.key else { return nil }
            spec.card?.rateKey = key
            return try? spec.validated()
        case .reading:
            return nil
        }
    }

    private var migratingLegacyForecast: APIDataSpec {
        guard isWttrWeather, usesEnglishPresetCopy, customLayout != true else { return self }
        var result = self
        let units = [
            "maxtempC": "°C", "mintempC": "°C", "avgtempC": "°C", "temp_C": "°C", "tempC": "°C", "FeelsLikeC": "°C",
            "maxtempF": "°F", "mintempF": "°F", "temp_F": "°F", "tempF": "°F", "chanceofrain": "%", "humidity": "%",
            "precipMM": "mm", "windspeedKmph": "km/h",
        ]
        for i in result.fields.indices {
            let component = result.fields[i].pointer.split(separator: "/").last.map(String.init) ?? ""
            if let unit = units[component] { result.fields[i].unit = unit }
            if ["maxtempC", "maxtempF"].contains(component) { result.fields[i].label = "High" }
            if ["mintempC", "mintempF"].contains(component) { result.fields[i].label = "Low" }
        }
        if let context = result.card?.contextKey,
            let field = result.fields.first(where: { $0.key == context }),
            field.pointer.contains("/nearest_area/"), !field.pointer.contains("/areaName/")
        {
            if let city = result.fields.first(where: { $0.pointer == "/nearest_area/0/areaName/0/value" }) {
                result.card?.contextKey = city.key
            } else if result.fields.count < 10, !result.keys.contains("weatherCity"), inputs?["weatherCity"] == nil {
                result.fields.append(
                    APIDataField(key: "weatherCity", label: "City", pointer: "/nearest_area/0/areaName/0/value"))
                result.card?.contextKey = "weatherCity"
            }
        }
        guard calculation == nil, (inputs ?? [:]).count <= 6 else { return result }
        var values = inputs ?? [:]
        var controls = inputControls
        if let parts = URLComponents(string: url), parts.path.split(separator: "/").count == 1,
            !url.contains("{"), !keys.contains("weatherLocation")
        {
            let place = String(parts.path.dropFirst()).removingPercentEncoding ?? String(parts.path.dropFirst())
            if !place.isEmpty {
                if let host = result.url.range(of: "wttr.in", options: .caseInsensitive), let range = result.url.range(
                    of: parts.percentEncodedPath,
                    range: host.upperBound..<result.url.endIndex)
                {
                    result.url.replaceSubrange(range, with: "/{weatherLocation}")
                    values["weatherLocation"] = place.replacingOccurrences(of: "+", with: " ").replacingOccurrences(
                        of: "_", with: " ")
                    controls.insert(APIDataControl(key: "weatherLocation", label: "City"), at: 0)
                }
            }
        }
        let dayIndices = Set(
            fields.compactMap { field -> String? in
                let parts = field.pointer.split(separator: "/")
                return parts.count > 2 && parts[0] == "weather" && ["0", "1", "2"].contains(String(parts[1]))
                    ? String(parts[1]) : nil
            })
        if dayIndices.count == 1, let day = dayIndices.first, !keys.contains("weatherDay"), values["weatherDay"] == nil
        {
            values["weatherDay"] = day
            controls.append(
                APIDataControl(key: "weatherDay", label: "Forecast", kind: "select", options: ["0", "1", "2"]))
            for i in result.fields.indices {
                result.fields[i].pointer = result.fields[i].pointer.replacingOccurrences(
                    of: "/weather/" + day + "/", with: "/weather/{weatherDay}/")
            }
        }
        result.inputs = values.isEmpty ? nil : values
        result.controls = controls.isEmpty ? nil : controls
        return result
    }
}
