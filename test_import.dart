import 'package:my_cloud_app/models/api_result.dart';

void main() {
  var x = ApiResult<int>.success(42);
  print(x);
}