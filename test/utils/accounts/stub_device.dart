import 'package:PiliPlus/http/api.dart';
import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/utils/accounts/account_manager/account_mgr.dart';
import 'package:dio/dio.dart';

/// Creating the anonymous slot normally requests device cookies. Keep these
/// tests offline, but still run the real account request/response interceptors.
void stubAccountNetwork() {
  Request();
  Request.dio.interceptors
    ..clear()
    ..add(AccountManager())
    ..add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          final exchange = options.path == Api.webExchangeCookie;
          handler.resolve(
            Response<dynamic>(
              requestOptions: options,
              statusCode: 200,
              data: exchange ? '' : {'code': -1},
              headers: Headers.fromMap({
                if (exchange)
                  'set-cookie': [
                    'DedeUserID=123; Domain=.bilibili.com; Path=/',
                    'SESSDATA=test-session; Domain=.bilibili.com; Path=/',
                  ],
              }),
            ),
            true,
          );
        },
      ),
    );
}
